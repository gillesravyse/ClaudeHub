import Foundation

/// A conversation as a phone shows it: what you said, what Claude said, and a
/// line per tool it ran — read from the transcript Claude Code writes, a piece
/// at a time.
///
/// The terminal is the wrong thing to read for this. It is as wide as the
/// Mac's window, redraws itself constantly, and only holds what fits on
/// screen; the transcript holds every message, once, in order.
enum RemoteTranscript {
    struct Chunk {
        var entries: [[String: Any]]
        /// Where the next read starts: the byte after the last whole line.
        var next: Int
        /// The file is shorter than where the client was: start over.
        var reset: Bool
    }

    /// How much of the end a first look reads to begin with.
    private static let tailBytes = 1_500_000
    /// A first look reads further back until it has this many messages, yours
    /// and Claude's. Screenshots and the copy of every request Claude Code
    /// now keeps (`api-request-blob`, a megabyte or more with pictures in it)
    /// can fill the first stretch without a single message.
    private static let wantedMessages = 30
    private static let maxTail = 32_000_000
    private static let maxChunk = 2_000_000
    /// A message with a few screenshots in it is one line of several
    /// megabytes. Only a line longer than this is stepped over.
    private static let maxLine = 64_000_000

    /// Everything after byte `requested`, or the tail when `requested` is
    /// negative (a first look) or past the end (the file was replaced).
    static func read(_ url: URL, from requested: Int, tail: Int = tailBytes) -> Chunk {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return Chunk(entries: [], next: requested, reset: false)
        }
        defer { try? handle.close() }
        let size = Int((try? handle.seekToEnd()) ?? 0)
        let session = url.deletingPathExtension().lastPathComponent
        // Where the session's agents are, to name them in what it says.
        let agents = agentsFolder(of: url)
        if requested >= 0, requested <= size {
            return onward(handle, from: requested, size: size, session: session, agents: agents)
        }
        return lastStretch(handle, size: size, tail: tail, reset: requested > size, session: session, agents: agents)
    }

    /// What was written after `start`, in whole lines: the last one may still
    /// be being written.
    private static func onward(_ handle: FileHandle, from start: Int, size: Int, session: String,
                               agents: URL?) -> Chunk {
        guard size > start else { return Chunk(entries: [], next: start, reset: false) }
        var end = min(size, start + maxChunk)
        var data = bytes(handle, start, end)
        // One line longer than a chunk: read on to where it ends.
        while data.lastIndex(of: 0x0A) == nil, end < size, end - start < maxLine {
            let more = min(size, end + maxChunk)
            data += bytes(handle, end, more)
            end = more
        }
        guard let lastNewline = data.lastIndex(of: 0x0A) else {
            // Longer than any message: step over it rather than stopping here
            // for good. Otherwise it is still being written.
            return Chunk(entries: [], next: end - start >= maxLine ? end : start, reset: false)
        }
        let consumed = lastNewline - data.startIndex + 1
        return Chunk(entries: entries(in: data.prefix(consumed), session: session, agents: agents),
                     next: start + consumed, reset: false)
    }

    /// The end of the conversation: `tail` bytes, and further back, a
    /// stretch at a time, until it holds enough messages.
    private static func lastStretch(_ handle: FileHandle, size: Int, tail: Int, reset: Bool,
                                    session: String, agents: URL?) -> Chunk {
        var found: [[String: Any]] = []
        var next: Int?          // after the last whole line
        var readFrom = size     // where the lines read so far begin
        var window = max(tail, 1)
        while true {
            let start = max(0, size - window)
            var data = bytes(handle, start, readFrom)
            if next == nil {
                // The last line may still be being written: stop before it.
                if let last = data.lastIndex(of: 0x0A) {
                    data = data.prefix(last + 1)
                    next = start + data.count
                    readFrom = start + data.count
                } else {
                    data = Data()
                }
            }
            // A stretch starts mid-line: that line is read whole next round.
            let skip = start > 0 ? (data.firstIndex(of: 0x0A).map { $0 + 1 } ?? data.count) : 0
            if skip < data.count {
                found = entries(in: data.subdata(in: skip..<data.count), session: session, agents: agents) + found
                readFrom = start + skip
            }
            let said = found.lazy.filter { ["user", "assistant"].contains($0["role"] as? String ?? "") }.count
            if start == 0 || said >= wantedMessages || window >= maxTail {
                return Chunk(entries: found, next: next ?? start, reset: reset)
            }
            window *= 2
        }
    }

    private static func bytes(_ handle: FileHandle, _ start: Int, _ end: Int) -> Data {
        guard end > start else { return Data() }
        try? handle.seek(toOffset: UInt64(start))
        return (try? handle.read(upToCount: end - start)) ?? Data()
    }

    private static func entries(in body: Data, session: String, agents: URL?) -> [[String: Any]] {
        var entries: [[String: Any]] = []
        for line in body.split(separator: 0x0A) {
            entries += parse(Data(line), session: session, agents: agents)
        }
        return entries
    }

    /// The first thing you asked in a session: what it was for, which the
    /// last messages alone do not always say.
    static func firstUserText(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 256 * 1024) else { return nil }
        for line in head.split(separator: 0x0A) {
            for entry in parse(Data(line)) where entry["role"] as? String == "user" {
                if let text = entry["text"] as? String, text != "[image]" { return text }
            }
        }
        return nil
    }

    // MARK: - One line

    private static let userMark = Data(#""type":"user""#.utf8)
    private static let assistantMark = Data(#""type":"assistant""#.utf8)
    private static let midTurnMark = Data(#""type":"queued_command""#.utf8)

    /// `session` is given when the page is reading along: what the
    /// conversation opens is then noted as something it may show.
    private static func parse(_ line: Data, session: String? = nil, agents: URL? = nil) -> [[String: Any]] {
        // Most of a transcript is tool output and bookkeeping; looking for the
        // kinds that matter is far cheaper than parsing every line.
        guard line.range(of: userMark) != nil || line.range(of: assistantMark) != nil
                || line.range(of: midTurnMark) != nil else { return [] }
        guard let parsed = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return [] }
        let object = readBetweenSteps(parsed) ?? parsed
        guard let type = object["type"] as? String,
              type == "user" || type == "assistant",
              (object["isSidechain"] as? Bool) != true,
              let message = object["message"] as? [String: Any] else { return [] }
        // A message from an agent or another session is marked meta, like the
        // bookkeeping that stays out, but it is worth reading.
        let origin = object["origin"] as? [String: Any]
        let peer = origin?["kind"] as? String == "peer" ? origin : nil
        guard (object["isMeta"] as? Bool) != true || peer != nil else { return [] }
        let time = object["timestamp"] as? String
        var entries: [[String: Any]] = []
        let midTurn = object["midTurn"] as? Bool == true
        func add(_ role: String, _ text: String, _ extra: [String: Any] = [:]) {
            var entry = extra
            entry["role"] = role
            entry["text"] = text
            if let time { entry["ts"] = time }
            if midTurn { entry["midTurn"] = true }
            entries.append(entry)
        }
        // Claude Code's summary of what came before, after a compaction: one
        // quiet line in the conversation, not a long message of yours.
        if type == "user", (object["isCompactSummary"] as? Bool) == true {
            let text = message["content"] as? String
                ?? (message["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            add("compacted", text)
            return entries
        }

        if type == "user", let peer {
            let from = peer["from"] as? String ?? ""
            let name = agentName(from, in: agents)
            if peer["handback"] as? Bool == true {
                // An agent's final report, as it wrote it.
                let report = (peer["handbackReportText"] as? String)?.nonEmpty
                    ?? (message["content"] as? String).flatMap { backgroundNews($0, agents: agents)?.text } ?? ""
                add("agent", report.trimmingCharacters(in: .whitespacesAndNewlines),
                    ["event": "report", "name": name ?? (peer["name"] as? String) ?? "an agent"])
            } else {
                let body = (peer["body"] as? String) ?? (message["content"] as? String) ?? ""
                var extra: [String: Any] = ["event": "message"]
                if let name { extra["name"] = name }
                add("agent", body.trimmingCharacters(in: .whitespacesAndNewlines), extra)
            }
            return entries
        }
        if type == "user" {
            // A background task or an agent reporting back, as the terminal
            // shows it, before it could pass for something you wrote.
            func heard(_ text: String) {
                if let news = backgroundNews(text, agents: agents) { add(news.role, news.text, news.extra) }
                else if let said = userText(text) { add(said.role, said.text) }
            }
            // An agent that ran in the foreground: its result is the end of it.
            if let result = object["toolUseResult"] as? [String: Any], let id = result["agentId"] as? String,
               (result["isAsync"] as? Bool) != true, result["status"] as? String == "completed" {
                let name = agentName(id, in: agents) ?? (result["description"] as? String) ?? "Agent"
                var extra: [String: Any] = ["event": "finished"]
                if let ms = (result["totalDurationMs"] as? NSNumber)?.doubleValue { extra["duration"] = ms / 1000 }
                if let tokens = (result["totalTokens"] as? NSNumber)?.intValue, tokens > 0 { extra["tokens"] = tokens }
                if let tools = (result["totalToolUseCount"] as? NSNumber)?.intValue { extra["tools"] = tools }
                add("agent", "Agent \"\(name)\" finished", extra)
            }
            if let text = message["content"] as? String {
                heard(text)
            } else if let blocks = message["content"] as? [[String: Any]] {
                for block in blocks {
                    switch block["type"] as? String {
                    case "text":
                        heard(block["text"] as? String ?? "")
                    case "image":
                        add("user", "[image]")
                    case "tool_result" where (block["is_error"] as? Bool) == true:
                        // The call it answers: text meant for the clipboard did not get there.
                        add("tool", clip(resultText(block), 240),
                            ["tool": "Error", "error": true, "id": block["tool_use_id"] as? String ?? ""])
                    default:
                        break
                    }
                }
            }
        } else if let blocks = message["content"] as? [[String: Any]] {
            func say(_ raw: String) {
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                // A page, picture or PDF it names: tappable on the phone,
                // as if it had opened it.
                let mentions = OpenedFiles.mentioned(in: text, cwd: object["cwd"] as? String)
                if let session, !mentions.isEmpty { OpenedFiles.note(mentions.map(\.item), session: session) }
                add("assistant", text, mentions.isEmpty ? [:] : ["links": mentions.map { mention -> [String: Any] in
                    var link = mention.item.json
                    link["text"] = mention.written
                    return link
                }])
            }
            for block in blocks {
                switch block["type"] as? String {
                case "text":
                    say(block["text"] as? String ?? "")
                case "thinking" where isNarration(block, display: object["thinkingDisplay"] as? String):
                    say(block["thinking"] as? String ?? "")
                case "tool_use":
                    let name = block["name"] as? String ?? "Tool"
                    let input = block["input"] as? [String: Any] ?? [:]
                    // An agent it starts, or a message it sends one, is a line
                    // of its own, as in the terminal, not one of the tools.
                    if name == "Agent" || name == "Task" {
                        let background = input["run_in_background"] as? Bool == true
                            || (input["run_in_background"] as? String)?.lowercased() == "true"
                        add("agent", (input["description"] as? String) ?? "Agent",
                            ["event": "started", "kind": (input["subagent_type"] as? String) ?? "",
                             "background": background])
                        break
                    }
                    if name == "SendMessage", let to = input["to"] as? String, let agent = agentName(to, in: agents) {
                        let said = (input["summary"] as? String) ?? (input["message"] as? String) ?? ""
                        add("agent", clip(said, 200), ["event": "sent", "name": agent])
                        break
                    }
                    var extra: [String: Any] = ["tool": displayName(name)]
                    if name == "Bash", (input["description"] as? String)?.nonEmpty != nil,
                       let command = (input["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) {
                        extra["command"] = clip(command.components(separatedBy: "\n").first ?? command, 300)
                    }
                    add("tool", detail(of: name, input), extra)
                    // Text it puts on the Mac's clipboard: a phone cannot get
                    // at that clipboard, so the text itself, to copy there.
                    if name == "Bash", let command = input["command"] as? String, let copied = CopiedText.of(command) {
                        add("copied", copied, ["id": block["id"] as? String ?? ""])
                    }
                    // What it opened on the Mac, as something the phone can open too.
                    if name == "Bash", let command = input["command"] as? String {
                        let items = OpenedFiles.targets(in: command, cwd: object["cwd"] as? String)
                            .map(OpenedFiles.item(for:))
                        if !items.isEmpty {
                            if let session { OpenedFiles.note(items, session: session) }
                            add("opened", "", ["items": items.map(\.json)])
                        }
                    }
                default:
                    break
                }
            }
        }
        return entries
    }

    /// What you send while Claude is busy, and what a background task or an
    /// agent reports meanwhile, is mostly read between two of its steps.
    /// Claude Code then writes it down as an attachment to that step, not as
    /// a message of its own: read as one, or it never shows here, and what
    /// you sent stays "Sending…" though Claude has read it.
    private static func readBetweenSteps(_ object: [String: Any]) -> [String: Any]? {
        guard object["type"] as? String == "attachment",
              let attachment = object["attachment"] as? [String: Any],
              attachment["type"] as? String == "queued_command",
              var content = attachment["prompt"] else { return nil }
        // A shell command (`!` in the prompt), as a user line has it.
        if attachment["commandMode"] as? String == "bash", let command = content as? String {
            content = "<bash-input>\(command)</bash-input>"
        }
        var line: [String: Any] = ["type": "user", "message": ["role": "user", "content": content]]
        line["isSidechain"] = object["isSidechain"]
        line["isMeta"] = attachment["isMeta"]
        line["origin"] = attachment["origin"]
        line["timestamp"] = object["timestamp"] ?? attachment["timestamp"]
        line["cwd"] = object["cwd"]
        // Read while Claude was at work: it did not wake Claude, which the
        // page needs to know to fold a turn.
        line["midTurn"] = true
        return line
    }

    /// What a user line says, with the wrappers Claude Code puts around
    /// commands and reminders taken off. Nil when nothing is left that a
    /// person typed or would want to see.
    private static func userText(_ raw: String) -> (role: String, text: String)? {
        var text = raw.replacingOccurrences(of: #"<system-reminder>[\s\S]*?</system-reminder>"#,
                                            with: "", options: .regularExpression)
        if let name = tag("command-name", in: text) {
            let args = tag("command-args", in: text) ?? ""
            let command = name.hasPrefix("/") ? name : "/" + name
            return ("note", args.isEmpty ? command : "\(command) \(args)")
        }
        if let command = tag("bash-input", in: text) { return ("user", "! " + command) }
        if text.contains("<local-command-stdout>") || text.contains("<bash-stdout>")
            || text.contains("<local-command-caveat>") { return nil }
        if text.contains("<task-notification>") { return ("note", "A background task reported back") }
        if text.contains("<agent-message") { return ("note", "A message from another session") }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("[Request interrupted") { return ("note", "Interrupted") }
        // A paste, as Claude Code hands it on: the text is what was pasted.
        text = text.replacingOccurrences(of: #"\n*</?pasted_content[^>]*>\n?"#, with: "\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return ("user", text)
    }

    // MARK: - Agents

    /// Where Claude Code keeps a session's agents: one transcript and one
    /// `.meta.json` (what it is for, and whether it finished) each.
    static func agentsFolder(of transcript: URL) -> URL {
        transcript.deletingPathExtension().appendingPathComponent("subagents")
    }

    private static let namesLock = NSLock()
    private static var names: [String: String] = [:]

    /// An agent's description, from its `.meta.json`; nil for an id that is
    /// not one of this session's agents (another session, say).
    private static func agentName(_ id: String, in folder: URL?) -> String? {
        guard let folder, !id.isEmpty, !id.contains("/") else { return nil }
        let meta = folder.appendingPathComponent("agent-\(id).meta.json")
        namesLock.lock()
        if let known = names[meta.path] { namesLock.unlock(); return known }
        namesLock.unlock()
        guard let data = try? Data(contentsOf: meta),
              let info = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let name = (info["description"] as? String)?.nonEmpty ?? (info["agentType"] as? String) ?? "Agent"
        namesLock.lock(); names[meta.path] = name; namesLock.unlock()
        return name
    }

    /// A task-notification, or a message from an agent, as one line: what
    /// the terminal says ("Agent "Audit" finished · 2m 30s", "Background
    /// command … completed"), and an agent's report in full. Nil for
    /// anything else.
    private static func backgroundNews(_ raw: String, agents: URL?) -> (role: String, text: String, extra: [String: Any])? {
        if raw.contains("<task-notification>") {
            let summary = tag("summary", in: raw) ?? "A background task reported back"
            guard summary.hasPrefix("Agent \"") else { return ("note", clip(summary, 200), [:]) }
            let status = tag("status", in: raw) ?? ""
            var extra: [String: Any] = [
                "event": status == "failed" ? "failed"
                    : summary.hasSuffix(" finished") ? "finished"
                    : status == "killed" || status == "stopped" ? "stopped" : "update",
            ]
            if let ms = usageNumber("duration_ms", in: raw) { extra["duration"] = ms / 1000 }
            if let tokens = usageNumber("subagent_tokens", in: raw) ?? usageNumber("total_tokens", in: raw), tokens > 0 {
                extra["tokens"] = Int(tokens)
            }
            if let tools = usageNumber("tool_uses", in: raw) { extra["tools"] = Int(tools) }
            return ("agent", clip(summary, 240), extra)
        }
        guard let open = raw.range(of: "<agent-message"),
              let head = raw.range(of: ">", range: open.upperBound..<raw.endIndex) else { return nil }
        let attributes = String(raw[open.upperBound..<head.lowerBound])
        let from = attributes.range(of: #"from="([^"]*)""#, options: .regularExpression)
            .map { String(attributes[$0].dropFirst(6).dropLast()) } ?? ""
        var body = String(raw[head.upperBound...])
        if let close = body.range(of: "</agent-message>") { body = String(body[..<close.lowerBound]) }
        let name = agentName(from, in: agents)
        // What an agent hands back when it is done: the report, without the
        // frame around it, and without the two spaces each line is indented by.
        if body.contains("[Subagent hand-back]") {
            if let start = body.range(of: "The report follows:") { body = String(body[start.upperBound...]) }
            let report = body.components(separatedBy: "\n")
                .map { $0.hasPrefix("  ") ? String($0.dropFirst(2)) : $0 }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return ("agent", report, ["event": "report", "name": name ?? "an agent"])
        }
        var extra: [String: Any] = ["event": "message"]
        if let name { extra["name"] = name }
        return ("agent", body.trimmingCharacters(in: .whitespacesAndNewlines), extra)
    }

    /// The agents of a session that are still at it: not marked finished,
    /// and written to in the last hours (one whose session ended without a
    /// word is not shown forever). With what each is doing now.
    /// `since`: when the session's process started. Agents live in it, so
    /// one that wrote nothing since then went with the last one.
    static func runningAgents(of transcript: URL, since: Date? = nil) -> [[String: Any]] {
        let folder = agentsFolder(of: transcript)
        let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)
        else { return [] }
        let now = Date()
        var list: [[String: Any]] = []
        var latest: [String: String]?
        for file in files where file.pathExtension == "jsonl" {
            guard let values = try? file.resourceValues(forKeys: Set(keys)),
                  let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) < 3 * 3600,
                  modified.timeIntervalSince(since ?? .distantPast) > -5 else { continue }
            let meta = file.deletingPathExtension().appendingPathExtension("meta.json")
            guard let data = try? Data(contentsOf: meta),
                  let info = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            // At work only while its own transcript says so: a turn that is
            // still going (a tool call waiting for its result, a notice just
            // in). A turn that ended is done, unless its last notice says it
            // waits on its own commands; the terminal lists those as
            // "waiting on 2 shells". Not being marked finished says little:
            // an agent whose session was restarted never is.
            if latest == nil { latest = latestNews(in: transcript) }
            let id = String(file.deletingPathExtension().lastPathComponent.dropFirst("agent-".count))
            let saysWaiting = latest?[id]?.contains("waiting on its own background work") == true
            let step = agentStep(of: file, now: now)
            let finished = info["finished"] as? Bool == true
            let waiting = !step.working && saysWaiting
            guard (step.working && !finished) || waiting else { continue }
            var item: [String: Any] = [
                "name": (info["description"] as? String)?.nonEmpty ?? "Agent",
                "kind": (info["agentType"] as? String) ?? "",
                "since": (values.creationDate ?? modified).timeIntervalSince1970,
                "lastAt": modified.timeIntervalSince1970,
            ]
            if waiting { item["doing"] = "waiting on its own background work" }
            else if let doing = step.doing { item["doing"] = doing }
            if let tokens = step.tokens { item["tokens"] = tokens }
            list.append(item)
        }
        return list.sorted { ($0["since"] as? Double ?? 0) < ($1["since"] as? Double ?? 0) }
    }

    private static var newsCache: [String: (size: UInt64, latest: [String: String])] = [:]

    /// The last task-notification of each agent, by agent id, from the end of
    /// the session's transcript. Read again only when the transcript grew.
    private static func latestNews(in transcript: URL) -> [String: String] {
        guard let handle = try? FileHandle(forReadingFrom: transcript) else { return [:] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        namesLock.lock()
        let cached = newsCache[transcript.path]
        namesLock.unlock()
        if let cached, cached.size == size { return cached.latest }
        // What was added since the last look, on top of what that found; the
        // first look reads the last 4 MB.
        var latest = cached.map { $0.size < size ? $0.latest : [:] } ?? [:]
        let from = cached.map { $0.size < size ? $0.size : 0 } ?? 0
        try? handle.seek(toOffset: max(from, size > 4_000_000 ? size - 4_000_000 : 0))
        let data = (try? handle.readToEnd()) ?? Data()
        let mark = Data("<task-notification>".utf8)
        for line in data.split(separator: 0x0A) where line.range(of: mark) != nil {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            let message = object["message"] as? [String: Any]
            let text = (message?["content"] as? String)
                ?? (message?["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n")
                ?? (object["content"] as? String) ?? ""
            if let id = tag("task-id", in: text), let summary = tag("summary", in: text) { latest[id] = summary }
        }
        namesLock.lock(); newsCache[transcript.path] = (size, latest); namesLock.unlock()
        return latest
    }

    /// Whether an agent is at work, from the end of its own transcript, and
    /// what it is doing: the tool it called ("Bash · Run the box tests"). Its
    /// last word decides: a tool call, or a tool's result it has yet to answer,
    /// is work; a turn ended ("end_turn") is not; a notice or a line of text
    /// from the last two minutes is work just begun or about to go on.
    /// `tokens`: what its last answer read and wrote, see `tokens(in:)`.
    private static func agentStep(of file: URL, now: Date) -> (working: Bool, doing: String?, tokens: Int?) {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return (false, nil, nil) }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 98_304 ? size - 98_304 : 0)
        guard let data = try? handle.readToEnd() else { return (false, nil, nil) }
        func toolLine(_ block: [String: Any]) -> String {
            let name = block["name"] as? String ?? "Tool"
            let what = detail(of: name, block["input"] as? [String: Any] ?? [:])
            return what.isEmpty ? displayName(name) : "\(displayName(name)) · \(clip(what, 90))"
        }
        let lines = data.split(separator: 0x0A)
        var tokens: Int?
        for line in lines.reversed() where line.range(of: assistantMark) != nil {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let message = object["message"] as? [String: Any],
                  let count = Self.tokens(in: message["usage"] as? [String: Any]) else { continue }
            tokens = count
            break
        }
        var answering = false   // its last word was a tool's result
        for line in lines.reversed()
        where line.range(of: assistantMark) != nil || line.range(of: userMark) != nil {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let type = object["type"] as? String, type == "assistant" || type == "user",
                  let message = object["message"] as? [String: Any] else { continue }
            let blocks = message["content"] as? [[String: Any]] ?? []
            let at = (object["timestamp"] as? String).flatMap(isoDate) ?? .distantPast
            let fresh = now.timeIntervalSince(at) < 120
            if type == "user" {
                if blocks.contains(where: { $0["type"] as? String == "tool_result" }) { answering = true; continue }
                if answering { continue }
                // A notice or a message for it: work only if it just came.
                return (fresh, fresh ? "reading a notice" : nil, tokens)
            }
            if let use = blocks.last(where: { $0["type"] as? String == "tool_use" }) { return (true, toolLine(use), tokens) }
            if answering { return (true, nil, tokens) }
            let ended = message["stop_reason"] as? String == "end_turn"
            let said = blocks.compactMap { ($0["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty }.last
            return (!ended && fresh, said.map { clip($0, 100) }, tokens)
        }
        return (false, nil, tokens)
    }

    /// An agent's tokens as the terminal counts them when it is done ("Done
    /// (4 tool uses · 57.6k tokens · 1m 8s)"): all that its last answer read
    /// and wrote. Every line of one answer carries the same count; a line
    /// Claude Code wrote itself carries none, and gives nil.
    private static func tokens(in usage: [String: Any]?) -> Int? {
        guard let usage else { return nil }
        let total = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"]
            .reduce(0) { $0 + ((usage[$1] as? NSNumber)?.intValue ?? 0) }
        return total > 0 ? total : nil
    }

    /// A number out of a notice's usage: `<tool_uses>12</tool_uses>`, or
    /// `tool_uses: 12` as some notices write it.
    private static func usageNumber(_ name: String, in raw: String) -> Double? {
        if let value = tag(name, in: raw).flatMap(Double.init) { return value }
        guard let range = raw.range(of: "\(name): ") else { return nil }
        return Double(raw[range.upperBound...].prefix { $0.isNumber })
    }

    private static func isoDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    private static func tag(_ name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"),
              let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex) else { return nil }
        return text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What Claude says between tool calls ("I found the cause, now I check
    /// X"), which the terminal shows as a line marked "summary", comes as a
    /// thinking block: its signature names it narration. Real thinking
    /// reaches the transcript without its text, and stays out.
    private static func isNarration(_ block: [String: Any], display: String?) -> Bool {
        guard let text = block["thinking"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if let kind = signatureKind(block["signature"] as? String ?? "") { return kind == "narration" }
        // A signature that names neither: in this display mode only the
        // narration carries text.
        return display == "updates"
    }

    /// The kind a thinking block's signature names near its start, read from
    /// the first 81 bytes: "narration" or "thinking", or nil.
    private static func signatureKind(_ signature: String) -> String? {
        var head = String(signature.prefix(108)).trimmingCharacters(in: CharacterSet(charactersIn: "="))
        head += String(repeating: "=", count: (4 - head.count % 4) % 4)
        guard let bytes = Data(base64Encoded: head) else { return nil }
        for kind in ["narration", "thinking"] where bytes.range(of: Data(kind.utf8)) != nil { return kind }
        return nil
    }

    private static func resultText(_ block: [String: Any]) -> String {
        if let text = block["content"] as? String { return text }
        let parts = (block["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        return parts.joined(separator: "\n")
    }

    /// `mcp__server__tool` reads as `tool`.
    private static func displayName(_ name: String) -> String {
        guard name.hasPrefix("mcp__") else { return name }
        return name.components(separatedBy: "__").last ?? name
    }

    /// The one thing about a tool call worth a glance: the command, the file,
    /// the pattern.
    private static func detail(of name: String, _ input: [String: Any]) -> String {
        func string(_ key: String) -> String? {
            (input[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        }
        let text: String?
        switch name {
        case "Bash":
            // What it is for, in Claude's words, rather than the command:
            // a line of shell with its paths is noise on a phone. The
            // command comes along on its own for when the line is opened.
            text = string("description") ?? string("command").map { $0.components(separatedBy: "\n").first ?? $0 }
        case "Read", "Edit", "Write", "MultiEdit", "NotebookEdit":
            text = string("file_path").map { path in
                path.split(separator: "/").suffix(2).joined(separator: "/")
            }
        case "Grep", "Glob":
            text = string("pattern")
        case "Agent", "Task":
            text = string("description")
        case "WebSearch":
            text = string("query")
        case "WebFetch":
            text = string("url")
        case "TodoWrite":
            text = "updated the to-do list"
        default:
            text = input.values.lazy.compactMap { $0 as? String }.first { !$0.isEmpty }
        }
        return clip(text ?? "", 160)
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }
}

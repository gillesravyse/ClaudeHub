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
        if requested >= 0, requested <= size {
            return onward(handle, from: requested, size: size, session: session)
        }
        return lastStretch(handle, size: size, tail: tail, reset: requested > size, session: session)
    }

    /// What was written after `start`, in whole lines: the last one may still
    /// be being written.
    private static func onward(_ handle: FileHandle, from start: Int, size: Int, session: String) -> Chunk {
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
        return Chunk(entries: entries(in: data.prefix(consumed), session: session),
                     next: start + consumed, reset: false)
    }

    /// The end of the conversation: `tail` bytes, and further back, a
    /// stretch at a time, until it holds enough messages.
    private static func lastStretch(_ handle: FileHandle, size: Int, tail: Int, reset: Bool,
                                    session: String) -> Chunk {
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
                found = entries(in: data.subdata(in: skip..<data.count), session: session) + found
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

    private static func entries(in body: Data, session: String) -> [[String: Any]] {
        var entries: [[String: Any]] = []
        for line in body.split(separator: 0x0A) {
            entries += parse(Data(line), session: session)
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

    /// `session` is given when the page is reading along: what the
    /// conversation opens is then noted as something it may show.
    private static func parse(_ line: Data, session: String? = nil) -> [[String: Any]] {
        // Most of a transcript is tool output and bookkeeping; looking for the
        // two kinds that matter is far cheaper than parsing every line.
        guard line.range(of: userMark) != nil || line.range(of: assistantMark) != nil else { return [] }
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let type = object["type"] as? String,
              type == "user" || type == "assistant",
              (object["isSidechain"] as? Bool) != true,
              (object["isMeta"] as? Bool) != true,
              let message = object["message"] as? [String: Any] else { return [] }
        let time = object["timestamp"] as? String
        var entries: [[String: Any]] = []
        func add(_ role: String, _ text: String, _ extra: [String: Any] = [:]) {
            var entry = extra
            entry["role"] = role
            entry["text"] = text
            if let time { entry["ts"] = time }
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

        if type == "user" {
            if let text = message["content"] as? String {
                if let said = userText(text) { add(said.role, said.text) }
            } else if let blocks = message["content"] as? [[String: Any]] {
                for block in blocks {
                    switch block["type"] as? String {
                    case "text":
                        if let said = userText(block["text"] as? String ?? "") { add(said.role, said.text) }
                    case "image":
                        add("user", "[image]")
                    case "tool_result" where (block["is_error"] as? Bool) == true:
                        add("tool", clip(resultText(block), 240), ["tool": "Error", "error": true])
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
                    add("tool", detail(of: name, input), ["tool": displayName(name)])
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
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("[Request interrupted") { return ("note", "Interrupted") }
        // A paste, as Claude Code hands it on: the text is what was pasted.
        text = text.replacingOccurrences(of: #"\n*</?pasted_content[^>]*>\n?"#, with: "\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return ("user", text)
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
            text = string("command").map { $0.components(separatedBy: "\n").first ?? $0 }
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

import Foundation

/// The weekly tidy's one question to Claude: of these quiet conversations in
/// one project, which are done and which still have something open? Apart
/// from `WeeklyTidy` so it can be tried on its own.
enum TidyJudge {

    struct Verdicts {
        var sessions: [String: (done: Bool, items: [String])]
        var summary: String
        var cost: Double
    }

    struct Failure: Error { let message: String }

    private static let instructions = """
        You tidy a developer's list of Claude Code chat sessions for one project. For every session \
        listed, decide:
        - done: the work is finished, abandoned, answered, or superseded by later sessions; nothing is \
        waiting on the developer or on Claude.
        - open: something is unfinished: work Claude was in the middle of, a question nobody answered, \
        a promised follow-up, a decision still pending.
        When unsure, choose open. For an open session, list the concrete open items: each one short \
        line in Dutch (the developer's language), specific enough to act on. Never invent items that \
        the digest does not support.
        Answer with JSON only, no prose and no code fence, exactly in this shape:
        {"sessions":[{"id":"<id>","verdict":"done","items":[]},{"id":"<id>","verdict":"open","items":["..."]}],\
        "summary":"<at most two Dutch sentences on what is still open in this project, or empty>"}
        """

    static func judge(project: ClaudeProject, sessions: [ClaudeSession],
                              claude: String, token: String?) -> Result<Verdicts, Failure> {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        var prompt = "Project: \(project.name)\nToday: \(formatter.string(from: Date()))\n"
        for session in sessions { prompt += "\n" + digest(session, formatter: formatter) }

        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/ClaudeHub/tidy")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: claude)
        process.arguments = ["-p", "--no-session-persistence", "--tools", "", "--strict-mcp-config",
                             "--setting-sources", "", "--model", "sonnet", "--output-format", "json",
                             "--system-prompt", instructions]
        process.currentDirectoryURL = folder
        var environment = ProcessInfo.processInfo.environment
        if let token { environment["CLAUDE_CODE_OAUTH_TOKEN"] = token }
        process.environment = environment
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        do { try process.run() } catch { return .failure(Failure(message: "could not start claude")) }
        input.fileHandleForWriting.write(Data(prompt.utf8))
        try? input.fileHandleForWriting.close()
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 240, execute: deadline)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()

        guard let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let message = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "no answer from claude"
            return .failure(Failure(message: String(message.prefix(200))))
        }
        guard (envelope["is_error"] as? Bool) != true, var text = envelope["result"] as? String else {
            return .failure(Failure(message: (envelope["result"] as? String).map { String($0.prefix(200)) }
                                    ?? "claude reported an error"))
        }
        // A fence around the JSON, despite being asked not to.
        if let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}") {
            text = String(text[open...close])
        }
        guard let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let list = json["sessions"] as? [[String: Any]] else {
            return .failure(Failure(message: "the answer was not the expected JSON"))
        }
        var verdicts = Verdicts(sessions: [:], summary: json["summary"] as? String ?? "",
                                cost: envelope["total_cost_usd"] as? Double ?? 0)
        for item in list {
            guard let id = item["id"] as? String, let verdict = item["verdict"] as? String else { continue }
            let items = (item["items"] as? [String] ?? []).filter { !$0.isEmpty }
            verdicts.sessions[id] = (verdict == "done", items)
        }
        return .success(verdicts)
    }

    /// What Claude gets to judge a conversation by: its title, the first
    /// question, the last few messages and how much tool work it saw.
    static func digest(_ session: ClaudeSession, formatter: DateFormatter) -> String {
        func clip(_ text: String, _ limit: Int) -> String {
            let flat = text.replacingOccurrences(of: "\n", with: " ")
            return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
        }
        var lines = ["### id: \(session.id)", "title: \(session.title)",
                     "last active: \(formatter.string(from: session.lastActivity))"]
        if let first = RemoteTranscript.firstUserText(session.fileURL) {
            lines.append("first question: \(clip(first, 400))")
        }
        let entries = RemoteTranscript.read(session.fileURL, from: -1, tail: 250_000).entries
        let tools = entries.filter { $0["role"] as? String == "tool" }.count
        let said = entries.filter { ["user", "assistant"].contains($0["role"] as? String ?? "") }.suffix(6)
        for entry in said {
            let who = entry["role"] as? String == "user" ? "developer" : "claude"
            lines.append("\(who): \(clip(entry["text"] as? String ?? "", 350))")
        }
        if tools > 0 { lines.append("(tool calls near the end: \(tools))") }
        return lines.joined(separator: "\n")
    }

}

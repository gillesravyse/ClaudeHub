import Foundation
import UniformTypeIdentifiers

/// What Claude opened on the Mac — a picture, a page it made, a PDF, a local
/// server — so a phone can see it too.
///
/// `open` puts a window on the Mac's screen, which is no use to someone
/// reading along on a phone. The command is in the transcript, though, so it
/// is read from there: each one becomes a card in the conversation, and the
/// file behind it can be fetched through a ticket.
///
/// Only what a conversation opened can be fetched, and only through a ticket
/// the signed-in page asked for: the Mac's files stay out of reach otherwise.
/// A page is served with a sandbox, so whatever script it runs has no access
/// to this app's address — not its storage, not its pairing code.
enum OpenedFiles {
    /// One thing a command opened, as the page shows it.
    struct Item {
        /// image, html, pdf, file, folder, app, web, localhost, missing, unknown
        let kind: String
        /// An absolute path or a URL; for `unknown`, the command's own words.
        let target: String
        let name: String

        var json: [String: Any] { ["kind": kind, "target": target, "name": name] }
    }

    // MARK: - Reading commands

    /// What the `open` commands in a shell command line open, as absolute
    /// paths or URLs where they can be worked out.
    ///
    /// Each Bash call is a fresh shell, so a variable means something only if
    /// the same command set it — `S=/tmp/x; open $S/a.png` — or it is HOME.
    /// A `cd` earlier in the line moves where relative paths start.
    static func targets(in command: String, cwd: String?) -> [String] {
        guard command.contains("open") else { return [] }
        var variables = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path]
        var directory = cwd ?? FileManager.default.homeDirectoryForCurrentUser.path
        var found: [String] = []
        for words in simpleCommands(withoutHeredocs(command), variables: &variables) {
            guard let first = words.first?.text else { continue }
            if first == "cd", words.count > 1, let dir = words[1].resolved {
                directory = absolute(dir, from: directory)
                continue
            }
            guard first == "open" || first == "/usr/bin/open" else { continue }
            var index = 1
            while index < words.count {
                let word = words[index]
                index += 1
                if word.text == "--args" { break }
                if ["-a", "-b", "--env", "--stdin", "--stdout", "--stderr", "-s"].contains(word.text) {
                    index += 1
                    continue
                }
                if word.text == "-u" { continue }   // the URL that follows is the target
                if word.text.hasPrefix("-") { continue }
                // `$(ls -t *.png | head -1)` and the like: no way to know.
                guard let value = word.resolved else { continue }
                if value.contains("://") { found.append(value); continue }
                let path = absolute(value, from: directory)
                // `open shots/*.png`: the shell hands `open` the files themselves.
                found += path.contains("*") || path.contains("?") ? expand(path) : [path]
            }
        }
        return found
    }

    /// The command without the text it feeds in through `<<EOF … EOF`: a
    /// file being written, a commit message, a script — words, not commands.
    private static func withoutHeredocs(_ command: String) -> String {
        guard command.contains("<<") else { return command }
        let lines = command.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var kept: [String] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            kept.append(line)
            index += 1
            let range = NSRange(line.startIndex..., in: line)
            for match in heredoc.matches(in: line, range: range) {
                guard let delimiter = Range(match.range(at: 2), in: line).map({ String(line[$0]) }) else { continue }
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces) != delimiter { index += 1 }
                index += 1
            }
        }
        return kept.joined(separator: "\n")
    }

    private static let heredoc = try! NSRegularExpression(pattern: #"(?<!<)<<(?!<)-?\s*(['"]?)([A-Za-z_][A-Za-z0-9_]*)\1"#)

    private struct Word {
        var text: String
        /// Nil when part of it could not be worked out: `$(…)`, an unknown variable.
        var resolved: String?
    }

    /// The command line as simple commands, each as words, with the
    /// assignments in it applied as it goes.
    private static func simpleCommands(_ line: String, variables: inout [String: String]) -> [[Word]] {
        var commands: [[Word]] = []
        var words: [Word] = []
        var text = ""
        var value: String? = ""
        var inWord = false
        var quote: Character?
        var chars = Array(line)
        chars.append("\n")
        var i = 0

        func endWord() {
            guard inWord else { return }
            // VAR=value before the command word, or after `export`, sets a variable.
            let assigning = words.isEmpty || (words.count == 1 && words[0].text == "export")
            if assigning, let eq = text.firstIndex(of: "="),
               text[..<eq].range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil {
                let name = String(text[..<eq])
                if let value, let at = value.firstIndex(of: "=") {
                    variables[name] = String(value[value.index(after: at)...])
                } else {
                    variables[name] = nil
                }
            } else {
                words.append(Word(text: text, resolved: value))
            }
            text = ""
            value = ""
            inWord = false
        }
        func endCommand() {
            endWord()
            if !words.isEmpty { commands.append(words) }
            words = []
        }
        func append(_ s: String, literal: String? = nil) {
            text += literal ?? s
            value = value.map { $0 + s }
            inWord = true
        }
        func expand() -> Bool {
            // At a `$`: a variable, or something that cannot be known.
            let next = i + 1 < chars.count ? chars[i + 1] : " "
            if next == "(" {
                append("", literal: "$(")
                value = nil
                return true
            }
            var name = ""
            var j = i + 1
            if next == "{" {
                j += 1
                while j < chars.count, chars[j] != "}" { name.append(chars[j]); j += 1 }
                j += 1
            } else {
                while j < chars.count, chars[j].isLetter || chars[j].isNumber || chars[j] == "_" { name.append(chars[j]); j += 1 }
            }
            guard !name.isEmpty else { return false }
            text += "$" + name
            if let known = variables[name] { value = value.map { $0 + known } } else { value = nil }
            inWord = true
            i = j - 1
            return true
        }

        while i < chars.count {
            let c = chars[i]
            if let q = quote {
                if c == q { quote = nil; inWord = true }
                else if q == "\"", c == "\\", i + 1 < chars.count { i += 1; append(String(chars[i])) }
                else if q == "\"", c == "$", expand() {}
                else if q == "\"", c == "`" { append("`"); value = nil }
                else { append(String(c)) }
            } else {
                switch c {
                case "'", "\"":
                    quote = c
                    inWord = true
                case "\\":
                    if i + 1 < chars.count {
                        i += 1
                        if chars[i] != "\n" { append(String(chars[i])) }
                    }
                case " ", "\t":
                    endWord()
                case "\n", ";", "&", "|", "(", ")":
                    endCommand()
                case "$":
                    if !expand() { append("$") }
                case "`":
                    append("`")
                    value = nil
                case "~" where !inWord:
                    let home = variables["HOME"] ?? ""
                    text += "~"
                    value = value.map { $0 + home }
                    inWord = true
                case "#" where !inWord:
                    // A comment, to the end of the line.
                    while i + 1 < chars.count, chars[i + 1] != "\n" { i += 1 }
                default:
                    append(String(c))
                }
            }
            i += 1
        }
        endCommand()
        return commands
    }

    private static func expand(_ pattern: String) -> [String] {
        var result = glob_t()
        defer { globfree(&result) }
        guard glob(pattern, 0, nil, &result) == 0 else { return [pattern] }
        let count = min(Int(result.gl_pathc), 24)
        let paths = (0..<count).compactMap { result.gl_pathv[$0].map { String(cString: $0) } }
        return paths.isEmpty ? [pattern] : paths
    }

    private static func absolute(_ path: String, from directory: String) -> String {
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path)
            : URL(fileURLWithPath: directory).appendingPathComponent(path)
        return url.standardizedFileURL.path
    }

    // MARK: - Paths Claude writes

    /// A page, a picture or a PDF named in what Claude writes, with the words
    /// it used for it.
    struct Mention {
        let written: String
        let item: Item
    }

    /// The pages, pictures and PDFs Claude names in what it writes:
    /// `/Users/…/index.html`, `~/Desktop/a.png`, or `docs/report.pdf` from the
    /// session's folder. Only files that are there now, and only paths with a
    /// slash: a bare `index.html` is too often a name in passing.
    static func mentioned(in text: String, cwd: String?) -> [Mention] {
        guard text.contains("/") else { return [] }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var seen = Set<String>()
        var found: [Mention] = []
        for match in mentionPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard found.count < 24, let range = Range(match.range(at: 1), in: text) else { continue }
            let written = String(text[range])
            guard written.count <= 1024, seen.insert(written).inserted else { continue }
            let path: String
            if written.hasPrefix("~/") { path = home + written.dropFirst() }
            else if written.hasPrefix("/") { path = URL(fileURLWithPath: written).standardizedFileURL.path }
            else if let cwd { path = absolute(written, from: cwd) }
            else { continue }
            let named = item(for: path)
            guard ["image", "html", "pdf"].contains(named.kind) else { continue }
            found.append(Mention(written: written, item: named))
        }
        return found
    }

    /// A path ending in a page, picture or PDF extension, not the tail of a
    /// longer word or address: `https://x.be/a/b.png` is a web link, and
    /// none of it is taken for a path.
    private static let mentionPattern = try! NSRegularExpression(
        pattern: #"(?<![\w/.~@%+:-])((?:~/|/|\.{1,2}/)?[\w.@%+~-]+(?:/[\w.@%+~,-]+)+\.(?:html?|xhtml|png|jpe?g|gif|webp|avif|bmp|tiff?|heic|heif|pdf))(?![\w/-])"#,
        options: [.caseInsensitive])

    // MARK: - What each one is

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "avif"]
    private static let htmlExtensions: Set<String> = ["html", "htm", "xhtml"]

    static func item(for target: String) -> Item {
        if target.hasPrefix("?") {
            let raw = String(target.dropFirst())
            return Item(kind: "unknown", target: raw, name: raw)
        }
        if let url = URL(string: target), let scheme = url.scheme?.lowercased(), scheme != "file" {
            let host = (url.host ?? "").lowercased()
            let local = ["localhost", "127.0.0.1", "0.0.0.0", "::1", "[::1]"].contains(host) || host.hasSuffix(".localhost")
            let kind = (scheme == "http" || scheme == "https") ? (local ? "localhost" : "web") : "unknown"
            return Item(kind: kind, target: target, name: target)
        }
        let path = target.hasPrefix("file://") ? (URL(string: target)?.path ?? target) : target
        let name = (path as NSString).lastPathComponent
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return Item(kind: "missing", target: path, name: name)
        }
        let ext = (path as NSString).pathExtension.lowercased()
        let kind: String
        // `.env` and the like are not for showing elsewhere, whatever was opened.
        if path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { kind = "hidden" }
        else if isDirectory.boolValue { kind = ext == "app" ? "app" : "folder" }
        else if imageExtensions.contains(ext) { kind = "image" }
        else if htmlExtensions.contains(ext) { kind = "html" }
        else if ext == "pdf" { kind = "pdf" }
        else { kind = "file" }
        return Item(kind: kind, target: path, name: name)
    }

    // MARK: - What each conversation opened

    private static let lock = NSLock()
    private static var opened: [String: Set<String>] = [:]
    /// Transcripts read in full for a check, and how long they were then.
    private static var scanned: [String: UInt64] = [:]

    /// Noted while the transcript is read for the page.
    static func note(_ items: [Item], session: String) {
        lock.lock(); defer { lock.unlock() }
        opened[session, default: []].formUnion(items.map(\.target))
    }

    /// Whether `target` is something this conversation opened. Asked of the
    /// transcript itself when the page knows of it from before this app
    /// started.
    static func wasOpened(_ target: String, session: String, transcript: URL?) -> Bool {
        lock.lock()
        if opened[session]?.contains(target) == true { lock.unlock(); return true }
        lock.unlock()
        guard let transcript,
              let size = (try? FileManager.default.attributesOfItem(atPath: transcript.path))?[.size] as? NSNumber,
              scanned[session] != size.uint64Value,
              let data = try? Data(contentsOf: transcript, options: .mappedIfSafe) else { return false }
        let mark = Data(#""name":"Bash""#.utf8)
        // A path Claude wrote names the file, so only lines holding that name
        // are read for one; the rest of a long transcript is passed over.
        let said = Data(#""type":"assistant""#.utf8)
        let name = Data((target as NSString).lastPathComponent.utf8)
        var found: [Item] = []
        for line in data.split(separator: 0x0A)
        where line.range(of: mark) != nil || (line.range(of: said) != nil && line.range(of: name) != nil) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  let message = object["message"] as? [String: Any],
                  let blocks = message["content"] as? [[String: Any]] else { continue }
            let cwd = object["cwd"] as? String
            for block in blocks {
                switch block["type"] as? String {
                case "tool_use" where block["name"] as? String == "Bash":
                    guard let command = (block["input"] as? [String: Any])?["command"] as? String else { continue }
                    found += targets(in: command, cwd: cwd).map(item(for:))
                case "text" where object["type"] as? String == "assistant":
                    found += mentioned(in: block["text"] as? String ?? "", cwd: cwd).map(\.item)
                default:
                    break
                }
            }
        }
        note(found, session: session)
        lock.lock(); defer { lock.unlock() }
        scanned[session] = size.uint64Value
        return opened[session]?.contains(target) == true
    }

    // MARK: - Tickets

    private struct Ticket {
        /// The file, or for a page the folder it is in.
        let root: URL
        /// Only `root` itself, not what is beside it.
        let single: Bool
        let expires: Date
    }

    private static var tickets: [String: Ticket] = [:]
    private static let ticketLife: TimeInterval = 12 * 3600

    /// A path under `/v/` that serves `file` — and for a page, the pictures,
    /// styles and scripts in its folder — for the next twelve hours.
    static func ticket(for file: URL, page: Bool) -> String {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        tickets = tickets.filter { $0.value.expires > now }
        if tickets.count > 2000, let oldest = tickets.min(by: { $0.value.expires < $1.value.expires }) {
            tickets[oldest.key] = nil
        }
        var bytes = [UInt8](repeating: 0, count: 18)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let id = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        let root = page ? file.deletingLastPathComponent() : file
        tickets[id] = Ticket(root: root, single: !page, expires: now.addingTimeInterval(ticketLife))
        let name = file.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "file"
        return "/v/\(id)/\(name)"
    }

    /// What a folder holding a page may hand out besides the page: what a
    /// page loads. Not its data, not its secrets, nothing hidden.
    private static let assetExtensions: Set<String> = imageExtensions.union(htmlExtensions).union([
        "svg", "ico", "css", "js", "mjs", "woff", "woff2", "ttf", "otf", "mp4", "webm", "mov", "mp3", "m4a", "wav",
    ])

    /// `/v/<ticket>/<path>`, or nil for anything that is not there or not allowed.
    static func serve(_ request: HTTPRequest) -> HTTPResponse? {
        let parts = request.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 3, parts[0] == "v" else { return nil }
        lock.lock()
        let ticket = tickets[parts[1]]
        lock.unlock()
        guard let ticket, ticket.expires > Date() else { return nil }
        let rest = Array(parts.dropFirst(2))
        guard !rest.contains(where: { $0 == ".." || $0.hasPrefix(".") }) else { return nil }

        let file: URL
        if ticket.single {
            guard rest == [ticket.root.lastPathComponent] else { return nil }
            file = ticket.root
        } else {
            file = rest.reduce(ticket.root) { $0.appendingPathComponent($1) }.standardizedFileURL
            let root = ticket.root.standardizedFileURL.path + "/"
            guard file.path.hasPrefix(root),
                  assetExtensions.contains(file.pathExtension.lowercased()) else { return nil }
        }
        let resolved = file.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), !isDirectory.boolValue,
              let attributes = try? FileManager.default.attributesOfItem(atPath: resolved.path),
              let size = (attributes[.size] as? NSNumber)?.intValue,
              size <= 64 * 1024 * 1024 else { return nil }
        let modified = attributes[.modificationDate] as? Date ?? Date()

        let ext = file.pathExtension.lowercased()
        var type = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        // The browser keeps a copy but asks each time whether it changed:
        // Claude often makes a picture again under the same name, and a kept
        // copy would show the one from before the fix. "Not changed" is a few
        // bytes; a page's pictures can be megabytes, slow over the bridge.
        let isPage = htmlExtensions.contains(file.pathExtension.lowercased())
        // A page carries a line of ours (see `escapeHandOff`): its tag says
        // which, so a kept copy without it is not taken for this one.
        let tag = "\"\(size)-\(Int64(modified.timeIntervalSince1970 * 1000))\(isPage ? "-esc1" : "")\""
        var headers = ["X-Content-Type-Options": "nosniff", "Cache-Control": "private, no-cache",
                       "Referrer-Policy": "no-referrer", "ETag": tag, "Last-Modified": httpDate.string(from: modified)]
        let raster = imageExtensions.contains(ext) && ext != "heic" && ext != "heif"
        let text = UTType(filenameExtension: ext)?.conforms(to: .text) == true && !htmlExtensions.contains(ext)
        if raster || ext == "pdf" || ["mp4", "webm", "mov", "mp3", "m4a", "wav"].contains(ext) {
            // Shown by the browser itself; nothing in them runs as this site.
        } else if htmlExtensions.contains(ext) || ext == "svg" || ext == "js" || ext == "mjs" || ext == "css"
                    || ["woff", "woff2", "ttf", "otf", "ico"].contains(ext) {
            // A page runs, but as nobody: no access to this app's storage or
            // its address, and no talking back to it.
            headers["Content-Security-Policy"] =
                "sandbox allow-scripts allow-popups allow-forms allow-modals allow-downloads; connect-src 'none'; frame-ancestors 'self'"
            if htmlExtensions.contains(ext) { type = "text/html; charset=utf-8" }
        } else if text {
            type = "text/plain; charset=utf-8"
            headers["Content-Security-Policy"] = "sandbox; default-src 'none'"
        } else {
            // A spreadsheet, a document: the phone opens it in its own viewer.
            headers["Content-Disposition"] = "attachment; filename*=UTF-8''"
                + (file.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file")
            headers["Content-Security-Policy"] = "sandbox; default-src 'none'"
        }
        if unchanged(request, tag: tag, modified: modified) {
            return HTTPResponse(status: 304, contentType: type, body: Data(), headers: headers)
        }
        guard var data = try? Data(contentsOf: resolved) else { return nil }
        if isPage { data.append(escapeHandOff) }
        return HTTPResponse(status: 200, contentType: type, body: data, headers: headers)
    }

    /// Once a page in the web app's viewer is clicked, the keys go to the
    /// page, and Esc never reached the app around it. This line passes it on,
    /// unless the page used it itself; opened in a tab of its own it does
    /// nothing. Pages run with scripts allowed, so it runs like theirs.
    private static let escapeHandOff = Data(("\n<script>addEventListener('keydown',function(e){"
        + "if(e.key==='Escape'&&!e.defaultPrevented&&parent!==window)parent.postMessage({claudehub:'escape'},'*')"
        + "});</script>\n").utf8)

    /// Whether the browser's kept copy is still this file. Its tag decides
    /// when it sends one, as it is finer than the date's whole seconds.
    private static func unchanged(_ request: HTTPRequest, tag: String, modified: Date) -> Bool {
        if let match = request.headers["if-none-match"] {
            return match.split(separator: ",").contains {
                let candidate = $0.trimmingCharacters(in: .whitespaces)
                return candidate == "*" || candidate == tag || candidate == "W/" + tag
            }
        }
        guard let since = request.headers["if-modified-since"].flatMap(httpDate.date(from:)) else { return false }
        return modified.timeIntervalSince1970.rounded(.down) <= since.timeIntervalSince1970
    }

    /// The date form HTTP uses: Sun, 13 Dec 2026 12:53:55 GMT.
    private static let httpDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()
}

import Foundation

/// The text a shell command puts on the Mac's clipboard, when the command
/// spells it out: a heredoc or a quoted string piped into pbcopy. A phone
/// cannot reach the Mac's clipboard, so the chat shows the text itself, with
/// a button to copy it there.
enum CopiedText {
    /// Any mail fits; past this it is no longer something to read in a chat.
    static let limit = 20_000

    static func of(_ command: String) -> String? {
        guard command.contains("pbcopy") else { return nil }
        guard let raw = heredoc(in: command) ?? quoted(in: command) else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    // MARK: - cat <<'EOF' | pbcopy

    private static let opener = try! NSRegularExpression(
        pattern: #"(?<!<)<<(?!<)(-?)\s*(?:'([^']+)'|"([^"]+)"|\\?([A-Za-z_][A-Za-z0-9_]*))"#)
    private static let pbcopy = try! NSRegularExpression(pattern: #"(?:^|[\s|;&(])pbcopy\b"#)

    /// `cat <<'EOF' | pbcopy`, `LC_ALL=… pbcopy <<'EOF'`: the lines up to the
    /// closing word. The bodies of other heredocs are stepped over, so a
    /// script or a note that only mentions pbcopy is not taken for one.
    private static func heredoc(in command: String) -> String? {
        let lines = command.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            let ns = line as NSString
            let opened = opener.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard !opened.isEmpty else { continue }
            // The bodies follow one after another, in the order they open.
            for match in opened {
                let strip = match.range(at: 1).length > 0
                guard let wordRange = [2, 3, 4].lazy.map({ match.range(at: $0) }).first(where: { $0.location != NSNotFound })
                else { continue }
                let word = ns.substring(with: wordRange)
                let literal = match.range(at: 4).location == NSNotFound || ns.substring(with: match.range).contains("\\")
                var body: [String] = []
                var closed = false
                while index < lines.count {
                    let next = strip ? String(lines[index].drop { $0 == "\t" }) : lines[index]
                    index += 1
                    if next == word { closed = true; break }
                    body.append(next)
                }
                guard closed else { return nil }
                if feedsPbcopy(line, at: match.range.location) {
                    let text = body.joined(separator: "\n")
                    return literal ? text : unquotedBody(text)
                }
            }
        }
        return nil
    }

    /// Whether the heredoc that opens at `location` goes into pbcopy: both in
    /// the same pipeline, not split by `;`, `&&` or `||`.
    private static func feedsPbcopy(_ line: String, at location: Int) -> Bool {
        let ns = line as NSString
        var start = 0
        for separator in [";", "&&", "||"] {
            let before = ns.range(of: separator, options: .backwards,
                                  range: NSRange(location: 0, length: location))
            if before.location != NSNotFound { start = max(start, before.location + before.length) }
        }
        var end = ns.length
        for separator in [";", "&&", "||"] {
            let after = ns.range(of: separator, range: NSRange(location: location, length: ns.length - location))
            if after.location != NSNotFound { end = min(end, after.location) }
        }
        let segment = ns.substring(with: NSRange(location: start, length: end - start))
        return pbcopy.firstMatch(in: segment, range: NSRange(location: 0, length: (segment as NSString).length)) != nil
    }

    // MARK: - printf '%s' "…" | pbcopy

    private static let printer = try! NSRegularExpression(
        pattern: #"(?:^|[\s;&|(])(printf|echo)((?:[ \t]+-[A-Za-z]+)*)[ \t]+(?=['"])"#)
    private static let intoPbcopy = try! NSRegularExpression(
        pattern: #"^[ \t]*\|[ \t]*(?:[A-Za-z_][A-Za-z0-9_]*=\S*[ \t]+)*pbcopy\b"#)

    /// `printf '%s' "…" | pbcopy`, `printf '%s\n' "line" "" "line" | pbcopy`
    /// or `echo "…" | pbcopy`: what it prints. Nil when a word holds a
    /// variable or a command to run: what that gives is not in the transcript.
    private static func quoted(in command: String) -> String? {
        let ns = command as NSString
        for match in printer.matches(in: command, range: NSRange(location: 0, length: ns.length)) {
            let program = ns.substring(with: match.range(at: 1))
            let flags = ns.substring(with: match.range(at: 2))
            guard let whole = Range(match.range, in: command) else { continue }
            var rest = command[whole.upperBound...]
            var words: [String] = []
            var ok = true
            while true {
                rest = rest.drop { $0 == " " || $0 == "\t" }
                if rest.hasPrefix("\\\n") { rest = rest.dropFirst(2); continue }
                guard let first = rest.first, !"|;&)<>\n".contains(first) else { break }
                guard let (word, after) = shellWord(rest) else { ok = false; break }
                words.append(word)
                rest = after
            }
            let after = String(rest)
            guard ok, !words.isEmpty,
                  intoPbcopy.firstMatch(in: after, range: NSRange(location: 0, length: (after as NSString).length)) != nil
            else { continue }
            if program == "printf" { return printf(words[0], Array(words.dropFirst())) }
            let text = words.joined(separator: " ")
            // zsh's echo reads \n and the like, unless told not to.
            return flags.contains("E") ? text : escapesRead(text)
        }
        return nil
    }

    /// What printf makes of a format with only %s in it: the format again
    /// for as long as there are words left. Nil for any other conversion.
    private static func printf(_ format: String, _ words: [String]) -> String? {
        var out = ""
        var left = words[...]
        repeat {
            let before = left.count
            // The format's own \n and the like are read; the words are not.
            var chars = escapesRead(format).makeIterator()
            while let c = chars.next() {
                guard c == "%" else { out.append(c); continue }
                switch chars.next() {
                case "%": out.append("%")
                case "s": out += left.popFirst() ?? ""
                default: return nil
                }
            }
            if left.count == before { break }
        } while !left.isEmpty
        return out
    }

    private static func escapesRead(_ text: String) -> String {
        var out = ""
        var chars = text.makeIterator()
        while let c = chars.next() {
            guard c == "\\", let next = chars.next() else { out.append(c); continue }
            switch next {
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "\\": out.append("\\")
            default: out.append(c); out.append(next)
            }
        }
        return out
    }

    /// One shell word made of quoted pieces (`'it'\''s'`, `"…"`), and what
    /// comes after it. Nil for a word with an expansion in it.
    private static func shellWord(_ text: Substring) -> (String, Substring)? {
        var word = ""
        var rest = text
        while let first = rest.first {
            switch first {
            case "'":
                guard let close = rest.dropFirst().firstIndex(of: "'") else { return nil }
                word += rest[rest.index(after: rest.startIndex)..<close]
                rest = rest[rest.index(after: close)...]
            case "\"":
                var piece = ""
                var at = rest.index(after: rest.startIndex)
                var closed = false
                while at < rest.endIndex {
                    let c = rest[at]
                    if c == "\"" { closed = true; break }
                    if c == "\\", rest.index(after: at) < rest.endIndex {
                        let next = rest[rest.index(after: at)]
                        // An escaped $ or ` stands for itself: marked until
                        // the check for expansions is done.
                        switch next {
                        case "$": piece.append("\u{2}")
                        case "`": piece.append("\u{3}")
                        case "\"", "\\": piece.append(next)
                        case "\n": break
                        default: piece.append(c); piece.append(next)
                        }
                        at = rest.index(at, offsetBy: 2)
                        continue
                    }
                    piece.append(c)
                    at = rest.index(after: at)
                }
                guard closed, !hasExpansion(piece) else { return nil }
                word += piece.replacingOccurrences(of: "\u{2}", with: "$").replacingOccurrences(of: "\u{3}", with: "`")
                rest = rest[rest.index(after: at)...]
            case "\\":
                let next = rest.index(after: rest.startIndex)
                guard next < rest.endIndex else { return nil }
                word.append(rest[next])
                rest = rest[rest.index(after: next)...]
            default:
                if first.isWhitespace || "|;&)<>".contains(first) { return (word, rest) }
                if first == "$" || first == "`" { return nil }
                word.append(first)
                rest = rest.dropFirst()
            }
        }
        return (word, rest)
    }

    /// An unquoted heredoc's body as the shell hands it on, or nil when the
    /// shell would fill something in. `\$`, `\`` and `\\` stand for themselves.
    private static func unquotedBody(_ text: String) -> String? {
        let marked = text.replacingOccurrences(of: "\\\\", with: "\u{1}")
            .replacingOccurrences(of: "\\$", with: "\u{2}")
            .replacingOccurrences(of: "\\`", with: "\u{3}")
        guard !hasExpansion(marked) else { return nil }
        return marked.replacingOccurrences(of: "\u{1}", with: "\\")
            .replacingOccurrences(of: "\u{2}", with: "$")
            .replacingOccurrences(of: "\u{3}", with: "`")
    }

    private static func hasExpansion(_ text: String) -> Bool {
        text.contains("`") || text.range(of: #"\$[A-Za-z_{(0-9@*#?!$-]"#, options: .regularExpression) != nil
    }
}

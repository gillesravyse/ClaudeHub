import Darwin
import Foundation

// gpg-agent's pinentry, for a smartcard PIN asked inside a ClaudeHub session:
// you are asked the way sudo asks for its password, in a panel on the Mac and
// in the web app, so a commit can be signed while you are at another computer.
//
// gpg-agent starts this program for every question it has. It runs the usual
// pinentry-mac beside it and passes the whole conversation through, so the
// agent talks to a real pinentry. Only a plain PIN question (GETPIN) from a
// ClaudeHub session is answered here instead: sessions carry
// PINENTRY_USER_DATA, which gpg hands to the agent and the agent to this
// program, naming the session, the socket and the token to ask with.
// Everything else, and every question from outside a session, is pinentry-mac
// as before. When ClaudeHub does not take the question (quit, refused) the
// question goes to pinentry-mac too: never worse than without this.
//
// ClaudeHub checks who is asking from its own side (this program, under
// gpg-agent, while a gpg of that session waits), not on this program's word.

let environment = ProcessInfo.processInfo.environment

/// Where pinentry-mac is: CLAUDEHUB_PINENTRY_FALLBACK, else the usual places.
func fallbackPinentry() -> String? {
    let candidates = [environment["CLAUDEHUB_PINENTRY_FALLBACK"],
                      "/opt/homebrew/bin/pinentry-mac",
                      "/usr/local/bin/pinentry-mac",
                      "/usr/local/MacGPG2/libexec/pinentry-mac.app/Contents/MacOS/pinentry-mac"]
    return candidates.compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) }
}

/// "claudehub:<tab>:<token>:<socket>", set by ClaudeHub for its sessions.
struct Session { let tab: String; let token: String; let socket: String }
func session() -> Session? {
    guard let data = environment["PINENTRY_USER_DATA"], data.hasPrefix("claudehub:") else { return nil }
    let parts = data.dropFirst("claudehub:".count).split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
    return Session(tab: String(parts[0]), token: String(parts[1]), socket: String(parts[2]))
}

guard let fallback = fallbackPinentry() else {
    FileHandle.standardError.write(Data("claudehub-pinentry: pinentry-mac not found\n".utf8))
    exit(1)
}

// Outside a session there is nothing to do here: become pinentry-mac.
guard let current = session() else {
    var argv: [UnsafeMutablePointer<CChar>?] = ([fallback] + CommandLine.arguments.dropFirst()).map { strdup($0) }
    argv.append(nil)
    execv(fallback, argv)
    exit(1)
}

signal(SIGPIPE, SIG_IGN)

// MARK: - pinentry-mac beside this program

let child = Process()
child.executableURL = URL(fileURLWithPath: fallback)
child.arguments = Array(CommandLine.arguments.dropFirst())
let toChild = Pipe(), fromChild = Pipe()
child.standardInput = toChild
child.standardOutput = fromChild
do { try child.run() } catch { exit(1) }

final class LineReader {
    private let handle: FileHandle
    private var buffer = Data()
    init(_ handle: FileHandle) { self.handle = handle }
    func next() -> String? {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                return String(decoding: line, as: UTF8.self)
            }
            let more = handle.availableData
            if more.isEmpty {
                guard !buffer.isEmpty else { return nil }
                defer { buffer.removeAll() }
                return String(decoding: buffer, as: UTF8.self)
            }
            buffer.append(more)
        }
    }
}

let agent = LineReader(FileHandle.standardInput)
let fromPinentry = LineReader(fromChild.fileHandleForReading)
func say(_ line: String) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }

/// pinentry-mac's answer to one command, passed on to the agent as it comes.
func relayAnswer() -> Bool {
    while let line = fromPinentry.next() {
        say(line)
        if line == "OK" || line.hasPrefix("OK ") || line.hasPrefix("ERR ") { return true }
    }
    return false
}

/// One command to pinentry-mac, its answer to the agent.
func pass(_ line: String) -> Bool {
    toChild.fileHandleForWriting.write(Data((line + "\n").utf8))
    return relayAnswer()
}

// MARK: - Asking ClaudeHub

/// Assuan text: %XX for the bytes a line cannot hold.
func unescape(_ text: String) -> String {
    var bytes: [UInt8] = []
    var input = Array(text.utf8)[...]
    while let byte = input.first {
        input = input.dropFirst()
        if byte == UInt8(ascii: "%"), input.count >= 2,
           let value = UInt8(String(decoding: input.prefix(2), as: UTF8.self), radix: 16) {
            bytes.append(value)
            input = input.dropFirst(2)
        } else {
            bytes.append(byte)
        }
    }
    return String(decoding: bytes, as: UTF8.self)
}

func escape(_ text: String) -> String {
    var out = ""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "%": out += "%25"
        case "\r": out += "%0D"
        case "\n": out += "%0A"
        default: out.unicodeScalars.append(scalar)
        }
    }
    return out
}

enum Answer { case pin(String), cancelled, notTaken }

/// The PIN from ClaudeHub; notTaken when ClaudeHub is not there or turns
/// the question down, so pinentry-mac asks instead.
func askClaudeHub(description: String, prompt: String, error: String, client: Int32) -> Answer {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return .notTaken }
    defer { close(fd) }
    var noSignal: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(current.socket.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return .notTaken }
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        raw.copyBytes(from: pathBytes)
        raw[pathBytes.count] = 0
    }
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return .notTaken }
    let request: [String: Any] = ["token": current.token, "kind": "pin", "tab": current.tab,
                                  "client": Int(client), "description": description, "prompt": prompt,
                                  "error": error]
    guard var line = try? JSONSerialization.data(withJSONObject: request) else { return .notTaken }
    line.append(0x0A)
    _ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    var reply = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while !reply.contains(0x0A) {
        let count = read(fd, &buffer, buffer.count)
        if count <= 0 { break }
        reply.append(buffer, count: count)
    }
    guard let first = reply.split(separator: 0x0A).first,
          let answer = (try? JSONSerialization.jsonObject(with: Data(first))) as? [String: Any] else { return .notTaken }
    if let pin = answer["password"] as? String { return .pin(pin) }
    if answer["refused"] as? Bool == true { return .notTaken }
    return .cancelled
}

// MARK: - The conversation

guard relayAnswer() else { exit(1) }   // pinentry-mac's greeting

// Every line also goes to pinentry-mac, so it knows what the agent said
// should it have to ask after all.
var description = "", prompt = "", error = "", repeating = false
var client: Int32 = 0   // the gpg the agent asks for: "OPTION owner=<pid>/<uid> <host>"
while let line = agent.next() {
    let space = line.firstIndex(of: " ")
    let command = (space.map { String(line[..<$0]) } ?? line).uppercased()
    let argument = space.map { String(line[line.index(after: $0)...]) } ?? ""
    switch command {
    case "OPTION" where argument.hasPrefix("owner="):
        client = Int32(argument.dropFirst("owner=".count).prefix { $0.isNumber }) ?? 0
    case "SETDESC": description = unescape(argument)
    case "SETPROMPT": prompt = unescape(argument)
    case "SETERROR": error = unescape(argument)
    case "SETREPEAT": repeating = true
    case "RESET": description = ""; prompt = ""; error = ""; repeating = false
    case "GETPIN":
        let shown = error
        error = ""   // a pinentry shows an error with one question only
        // A new passphrase (asked twice) is chosen at the Mac; a PIN can be
        // given from anywhere.
        guard !repeating else { break }
        switch askClaudeHub(description: description, prompt: prompt, error: shown, client: client) {
        case .pin(let pin):
            say("D " + escape(pin))
            say("OK")
            continue
        case .cancelled:
            say("ERR 83886179 Operation cancelled <Pinentry>")
            continue
        case .notTaken:
            break
        }
    default: break
    }
    guard pass(line) else { break }
    if command == "BYE" { break }
}
try? toChild.fileHandleForWriting.close()
child.waitUntilExit()
exit(0)

import Darwin
import Foundation

// What sudo runs to read a password when there is no terminal to read it
// from — which is the case for every command Claude runs. It asks ClaudeHub,
// and ClaudeHub asks you: on the Mac, or in the web app when you are away.
//
// The prompt is the first argument. The password goes to stdout on a line of
// its own; no answer, or a refusal, exits 1 and sudo stops.
//
// ClaudeHub checks who is asking from its own side — this program's parent
// must be sudo, under a session it started — so nothing here needs to be
// trusted for what it says.

let environment = ProcessInfo.processInfo.environment
guard let path = environment["CLAUDEHUB_ASKPASS_SOCKET"],
      let token = environment["CLAUDEHUB_ASKPASS_TOKEN"] else { exit(1) }
let prompt = CommandLine.arguments.dropFirst().first ?? "Password:"

let fd = socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0 else { exit(1) }
var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(path.utf8)
guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { exit(1) }
withUnsafeMutableBytes(of: &address.sun_path) { raw in
    raw.copyBytes(from: pathBytes)
    raw[pathBytes.count] = 0
}
let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard connected == 0 else { exit(1) }

let request: [String: Any] = ["token": token, "prompt": prompt]
guard var line = try? JSONSerialization.data(withJSONObject: request) else { exit(1) }
line.append(0x0A)
_ = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }

// The answer comes once you have given it: no time limit here, ClaudeHub
// keeps that.
var reply = Data()
var buffer = [UInt8](repeating: 0, count: 4096)
while !reply.contains(0x0A) {
    let count = read(fd, &buffer, buffer.count)
    if count <= 0 { break }
    reply.append(buffer, count: count)
}
close(fd)

guard let first = reply.split(separator: 0x0A).first,
      let answer = (try? JSONSerialization.jsonObject(with: Data(first))) as? [String: Any],
      let password = answer["password"] as? String else { exit(1) }
FileHandle.standardOutput.write(Data((password + "\n").utf8))
exit(0)

import Foundation
import Network

/// One request, read whole: small JSON calls and a single page are all this
/// server ever answers, so there is no streaming and no keep-alive.
struct HTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    /// Header names in lower case.
    let headers: [String: String]
    let body: Data
    /// The address the request came from, for counting wrong pairing codes.
    let client: String

    var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    }
}

struct HTTPResponse {
    var status: Int
    var contentType: String
    var body: Data
    var headers: [String: String] = [:]
    /// Set for an answer that takes a while: called with the reply to send
    /// once it is ready, instead of this response being sent.
    var later: ((@escaping (HTTPResponse) -> Void) -> Void)?

    static func json(_ value: Any, status: Int = 200) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: value)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    /// What a host that does not exist answers: nothing to tell it apart.
    static let notFound = HTTPResponse(status: 404, contentType: "text/plain; charset=utf-8",
                                       body: Data("Not Found".utf8))

    static func error(_ message: String, status: Int, extra: [String: Any] = [:]) -> HTTPResponse {
        var value = extra
        value["error"] = message
        return .json(value, status: status)
    }
}

/// A minimal HTTP server on Network.framework, for `RemoteAccess`.
///
/// It only takes connections from addresses that cannot come from the open
/// internet — this Mac, the home network, Tailscale — and everything behind
/// `/api/` also needs the pairing code. Both, not either: a café's Wi-Fi is a
/// private network too.
final class RemoteServer {
    typealias Handler = (HTTPRequest, @escaping (HTTPResponse) -> Void) -> Void

    private let listener: NWListener
    private let queue = DispatchQueue(label: "ClaudeHub.RemoteServer")
    private let handler: Handler
    /// Whether the local network may connect, besides this Mac and Tailscale.
    /// Plain HTTP there carries the pairing code and the session where anyone
    /// on that network can read them, so it is off unless asked for. Set from
    /// the main queue; a stale read for one connection does no harm.
    var allowLocalNetwork = false
    /// Open connections, counted on `queue`: past the cap, new ones are
    /// dropped instead of each holding a buffer.
    private var active = 0
    /// Room for a photo or a PDF sent from a phone.
    private static let maxBody = 1 << 20
    private static let maxUpload = 32 << 20
    private static let maxHead = 64 * 1024
    private static let maxConnections = 48
    /// A connection that has not sent a whole request by then is not going to.
    /// An upload is held to it only while nothing comes in: over the bridge's
    /// relay a big piece takes longer than this, and is still on its way.
    private static let requestTimeout: TimeInterval = 30
    /// The most one upload request may take, however steadily it comes in.
    private static let uploadTimeout: TimeInterval = 15 * 60
    /// An answer that takes a while (a recording written out, a picture of a
    /// page) gets this long, counted from when the request is in; after it,
    /// the connection goes, answered or not.
    private static let answerTimeout: TimeInterval = 240

    /// Requests whose body is a file rather than JSON: they may be large, and
    /// are not held to the JSON-only rule.
    static func takesRawBody(_ path: String) -> Bool {
        path == "/api/upload" || path == "/api/transcribe"
    }

    init(port: UInt16, handler: @escaping Handler) throws {
        guard let port = NWEndpoint.Port(rawValue: port) else {
            throw NWError.posix(.EINVAL)
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters, on: port)
        self.handler = handler
    }

    /// `onState` is called on the main queue.
    func start(onState: @escaping (NWListener.State) -> Void) {
        listener.stateUpdateHandler = { state in
            DispatchQueue.main.async { onState(state) }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        guard active < Self.maxConnections,
              let client = Self.allowedClient(connection.endpoint, localNetwork: allowLocalNetwork) else {
            connection.cancel()
            return
        }
        active += 1
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed: connection.cancel()
            case .cancelled: self?.active -= 1
            default: break
            }
        }
        connection.start(queue: queue)
        let pending = Pending()
        watchReceiving(connection, pending: pending)
        read(connection, client: client, pending: pending)
    }

    /// Lets a request take as long as it keeps coming, up to its limit.
    private func watchReceiving(_ connection: NWConnection, pending: Pending) {
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, !pending.complete else { return }
            let now = Date()
            let late = pending.isUpload
                ? now.timeIntervalSince(pending.lastByte) > Self.requestTimeout
                    || now.timeIntervalSince(pending.started) > Self.uploadTimeout
                : now.timeIntervalSince(pending.started) > Self.requestTimeout
            if late { connection.cancel() } else { self.watchReceiving(connection, pending: pending) }
        }
    }

    /// The bytes of one request so far, in one place: passing a `Data` from
    /// read to read copied all of it each time, so a big body cost the square
    /// of its size.
    private final class Pending {
        var data = Data()
        var reserved = false
        /// All of it is in: from here on, only the answer is awaited.
        var complete = false
        /// An upload, as its head says: its body may take a while.
        var isUpload = false
        let started = Date()
        var lastByte = Date()
    }

    private func read(_ connection: NWConnection, client: String, pending: Pending) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            if let data, !data.isEmpty {
                pending.data.append(data)
                pending.lastByte = Date()
            }
            switch Self.parse(pending, client: client) {
            case .complete(let request):
                pending.complete = true
                self.queue.asyncAfter(deadline: .now() + Self.answerTimeout) { connection.cancel() }
                self.handler(request) { response in
                    self.queue.async { self.send(response, on: connection) }
                }
            case .tooLarge(let upload):
                self.send(upload ? .error("The file is too big: 32 MB at most.", status: 413) : .notFound,
                          on: connection)
            case .invalid:
                self.send(.error("Bad request", status: 400), on: connection)
            case .incomplete:
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.read(connection, client: client, pending: pending)
                }
            }
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        // A 304 has no body, and a length there would be read as the length
        // of the copy the browser keeps.
        let unchanged = response.status == 304
        if !unchanged {
            head += "Content-Type: \(response.contentType)\r\n"
            head += "Content-Length: \(response.body.count)\r\n"
        }
        // Defaults that give way to a response's own: a browser reads two
        // Cache-Control lines as one, and no-store then wins over the rest.
        let own = Set(response.headers.keys.map { $0.lowercased() })
        for (name, value) in [("Cache-Control", "no-store"), ("X-Content-Type-Options", "nosniff"),
                              ("Referrer-Policy", "no-referrer")] where !own.contains(name.lowercased()) {
            head += "\(name): \(value)\r\n"
        }
        for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
        head += "Connection: close\r\n\r\n"
        var data = Data(head.utf8)
        if !unchanged { data.append(response.body) }
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: - Parsing

    private enum Parsed {
        case incomplete
        case invalid
        /// Bigger than this kind of request may be; `upload` says which limit.
        case tooLarge(upload: Bool)
        case complete(HTTPRequest)
    }

    /// The head decides how much body to wait for, before any of it is kept:
    /// only an upload may be large.
    private static func parse(_ pending: Pending, client: String) -> Parsed {
        let buffer = pending.data
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return buffer.count > maxHead ? .invalid : .incomplete
        }
        guard end.lowerBound <= maxHead,
              let head = String(data: buffer.subdata(in: 0..<end.lowerBound), encoding: .utf8) else {
            return .invalid
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return .invalid }
        let method = requestLine[0].uppercased()
        let target = String(requestLine[1])
        // An origin-form target only: "//host/path" would be read as a host,
        // and the path after it slip past rules written for the path.
        guard target.hasPrefix("/"), !target.hasPrefix("//") else { return .invalid }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let components = URLComponents(string: target)
        let path = components?.path ?? target
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0 else { return .invalid }
        let upload = method == "POST" && takesRawBody(path)
        guard length <= (upload ? maxUpload : maxBody) else { return .tooLarge(upload: upload) }
        pending.isUpload = upload
        let bodyStart = end.upperBound
        if !pending.reserved {
            pending.data.reserveCapacity(bodyStart + length)
            pending.reserved = true
        }
        guard buffer.count - bodyStart >= length else { return .incomplete }

        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return .complete(HTTPRequest(
            method: method,
            path: path,
            query: query,
            headers: headers,
            body: buffer.subdata(in: bodyStart..<(bodyStart + length)),
            client: client
        ))
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 507: return "Insufficient Storage"
        case 500: return "Internal Server Error"
        case 429: return "Too Many Requests"
        case 503: return "Service Unavailable"
        default: return "Error"
        }
    }

    // MARK: - Who may connect

    /// The client's address when it may connect, nil otherwise: this Mac and
    /// Tailscale always (WireGuard encrypts the way), the local network only
    /// with `localNetwork`.
    static func allowedClient(_ endpoint: NWEndpoint, localNetwork: Bool) -> String? {
        guard case let .hostPort(host, _) = endpoint else { return nil }
        func v4(_ bytes: [UInt8]) -> Bool {
            guard bytes.count == 4 else { return false }
            return bytes[0] == 127 || isTailscale(v4: bytes) || (localNetwork && isPrivate(v4: bytes))
        }
        switch host {
        case .ipv4(let address):
            return v4([UInt8](address.rawValue)) ? "\(address)" : nil
        case .ipv6(let address):
            let bytes = [UInt8](address.rawValue)
            guard bytes.count == 16 else { return nil }
            // An IPv4 client on a dual-stack listener: ::ffff:a.b.c.d
            if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
                return v4(Array(bytes[12..<16])) ? "\(address)" : nil
            }
            let loopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
            let tailscale = bytes[0..<6] == [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]
            let linkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
            let uniqueLocal = (bytes[0] & 0xfe) == 0xfc
            return loopback || tailscale || (localNetwork && (linkLocal || uniqueLocal)) ? "\(address)" : nil
        default:
            return nil
        }
    }

    /// Tailscale's address of the client, if it came over Tailscale.
    static func isTailscale(client: String) -> Bool {
        let bytes = client.split(separator: ".").compactMap { UInt8($0) }
        return isTailscale(v4: bytes) || client.lowercased().hasPrefix("fd7a:115c:a1e0:")
    }

    /// This Mac, the private ranges a home network uses, link-local, and
    /// Tailscale's 100.64.0.0/10.
    static func isPrivate(v4 bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        return bytes[0] == 127
            || bytes[0] == 10
            || (bytes[0] == 172 && (16...31).contains(bytes[1]))
            || (bytes[0] == 192 && bytes[1] == 168)
            || (bytes[0] == 169 && bytes[1] == 254)
            || isTailscale(v4: bytes)
    }

    static func isTailscale(v4 bytes: [UInt8]) -> Bool {
        bytes.count == 4 && bytes[0] == 100 && (64...127).contains(bytes[1])
    }
}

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
    /// Room for a photo or a PDF sent from a phone.
    private static let maxRequest = 32 << 20
    /// A connection that has not sent a whole request by then is not going to.
    private static let requestTimeout: TimeInterval = 30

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
        guard let client = Self.allowedClient(connection.endpoint) else {
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.requestTimeout) { connection.cancel() }
        read(connection, client: client, buffer: Data())
    }

    private func read(_ connection: NWConnection, client: String, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard buffer.count <= Self.maxRequest else {
                return self.send(.error("Request too large", status: 413), on: connection)
            }
            switch Self.parse(buffer, client: client) {
            case .complete(let request):
                self.handler(request) { response in
                    self.queue.async { self.send(response, on: connection) }
                }
            case .invalid:
                self.send(.error("Bad request", status: 400), on: connection)
            case .incomplete:
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.read(connection, client: client, buffer: buffer)
                }
            }
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        head += "Content-Type: \(response.contentType)\r\n"
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "X-Content-Type-Options: nosniff\r\n"
        head += "Referrer-Policy: no-referrer\r\n"
        for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
        head += "Connection: close\r\n\r\n"
        var data = Data(head.utf8)
        data.append(response.body)
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: - Parsing

    private enum Parsed {
        case incomplete
        case invalid
        case complete(HTTPRequest)
    }

    private static func parse(_ buffer: Data, client: String) -> Parsed {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
        guard let head = String(data: buffer.subdata(in: 0..<end.lowerBound), encoding: .utf8) else {
            return .invalid
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return .invalid }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0, length <= maxRequest else { return .invalid }
        let bodyStart = end.upperBound
        guard buffer.count - bodyStart >= length else { return .incomplete }

        let target = String(requestLine[1])
        let components = URLComponents(string: target)
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return .complete(HTTPRequest(
            method: requestLine[0].uppercased(),
            path: components?.path ?? target,
            query: query,
            headers: headers,
            body: buffer.subdata(in: bodyStart..<(bodyStart + length)),
            client: client
        ))
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        case 429: return "Too Many Requests"
        case 503: return "Service Unavailable"
        default: return "Error"
        }
    }

    // MARK: - Who may connect

    /// The client's address when it is one that cannot come from the open
    /// internet, nil otherwise.
    static func allowedClient(_ endpoint: NWEndpoint) -> String? {
        guard case let .hostPort(host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let address):
            return isPrivate(v4: [UInt8](address.rawValue)) ? "\(address)" : nil
        case .ipv6(let address):
            let bytes = [UInt8](address.rawValue)
            guard bytes.count == 16 else { return nil }
            // An IPv4 client on a dual-stack listener: ::ffff:a.b.c.d
            if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
                return isPrivate(v4: Array(bytes[12..<16])) ? "\(address)" : nil
            }
            let loopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
            let linkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
            // fc00::/7, which holds Tailscale's fd7a:115c:a1e0::/48.
            let uniqueLocal = (bytes[0] & 0xfe) == 0xfc
            return loopback || linkLocal || uniqueLocal ? "\(address)" : nil
        default:
            return nil
        }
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

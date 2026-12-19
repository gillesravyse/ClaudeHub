import AppKit
import Combine
import Network
import SystemConfiguration

/// Your sessions from your phone, or from another computer: a small web app
/// that ClaudeHub serves itself, on this network and over Tailscale.
///
/// The sessions keep running here, in the tabs they already run in, under the
/// accounts they already run as. A phone only reads them and types into them,
/// so switching account, the status dots and everything else ClaudeHub does
/// keep working the way they do at the desk — which is the point: Claude's own
/// Remote Control will not run on the per-tab tokens that switching relies on.
///
/// Off until you turn it on. Pairing is a code in a QR code, shown in the
/// Remote Access window; a new code locks out every device paired before.
final class RemoteAccess: ObservableObject {
    static let shared = RemoteAccess()

    /// 7861; CLAUDEHUB_REMOTE_PORT moves it, for running a second build beside
    /// the one in use.
    let port: UInt16 = UInt16(ProcessInfo.processInfo.environment["CLAUDEHUB_REMOTE_PORT"] ?? "") ?? 7861

    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(enabled, forKey: Keys.enabled)
            apply()
        }
    }
    /// Holds off idle sleep while remote access is on: a Mac that has gone to
    /// sleep is a phone that cannot reach anything.
    @Published var keepAwake: Bool {
        didSet {
            guard keepAwake != oldValue else { return }
            defaults.set(keepAwake, forKey: Keys.keepAwake)
            holdAwake()
        }
    }
    /// An ntfy topic — or a whole `https://server/topic` for your own server —
    /// to tell your phone when a session finishes or needs you.
    @Published var ntfyTopic: String {
        didSet { defaults.set(ntfyTopic, forKey: Keys.ntfyTopic) }
    }
    /// The public address the bridge serves this Mac on, e.g.
    /// `https://bridge.example.com` — see `docs`-free summary in `RemoteAPI`.
    @Published var publicURL: String {
        didSet { defaults.set(publicURL, forKey: Keys.publicURL) }
    }
    /// Lets the local network connect over plain HTTP, besides Tailscale and
    /// the bridge. Off: on someone else's Wi-Fi, plain HTTP shows the pairing
    /// code and the session to anyone listening.
    @Published var allowLocalNetwork: Bool {
        didSet {
            defaults.set(allowLocalNetwork, forKey: Keys.allowLocalNetwork)
            server?.allowLocalNetwork = allowLocalNetwork
        }
    }
    @Published private(set) var pairingCode: String
    @Published private(set) var listening = false
    @Published private(set) var problem: String?
    /// When a paired device last asked for anything.
    @Published private(set) var lastSeen: Date?

    private(set) weak var store: SessionStore?
    private(set) weak var tabs: TabsModel?
    private(set) weak var accounts: AccountStore?
    private(set) weak var usage: UsageStore?
    private(set) weak var cursorUsage: CursorUsageStore?

    private let defaults = UserDefaults.standard
    private var server: RemoteServer?
    private var awakeActivity: NSObjectProtocol?
    private var failures: [String: (count: Int, since: Date)] = [:]
    private var loginFailures: [String: (count: Int, since: Date)] = [:]
    /// Wrong two-step codes from everywhere together, this past hour: the cap
    /// that holds however many addresses a guesser rotates through.
    private var recentWrongCodes: [Date] = []
    private var signInPausedUntil: Date?
    /// The tabs a device is looking at right now, so it is not also sent a
    /// notification about what it can see happen.
    private var viewedAt: [String: Date] = [:]
    private var transcripts: [String: URL] = [:]
    private var lastSessionsRefresh: Date?
    private var lastLimitsRefresh: Date?

    private enum Keys {
        static let enabled = "remoteAccessEnabled"
        static let keepAwake = "remoteAccessKeepAwake"
        static let ntfyTopic = "remoteAccessNtfyTopic"
        static let pairingCode = "remoteAccessPairingCode"
        static let publicURL = "remoteAccessPublicURL"
        static let allowLocalNetwork = "remoteAccessAllowLocalNetwork"
    }

    private init() {
        enabled = defaults.bool(forKey: Keys.enabled)
        keepAwake = defaults.object(forKey: Keys.keepAwake) as? Bool ?? true
        ntfyTopic = defaults.string(forKey: Keys.ntfyTopic) ?? ""
        publicURL = defaults.string(forKey: Keys.publicURL) ?? ""
        allowLocalNetwork = defaults.bool(forKey: Keys.allowLocalNetwork)
        if let code = defaults.string(forKey: Keys.pairingCode), code.count >= 32 {
            pairingCode = code
        } else {
            pairingCode = Self.makeCode()
            defaults.set(pairingCode, forKey: Keys.pairingCode)
        }
    }

    /// The window's stores, handed over once it exists. The server waits for
    /// them: without them there is nothing to serve.
    func attach(store: SessionStore, tabs: TabsModel, accounts: AccountStore, usage: UsageStore,
                cursorUsage: CursorUsageStore) {
        guard self.store == nil else { return }
        self.store = store
        self.tabs = tabs
        self.accounts = accounts
        self.usage = usage
        self.cursorUsage = cursorUsage
        apply()
        TailscaleWatch.shared.start()
    }

    /// Every device paired before has to scan the new code.
    func newPairingCode() {
        pairingCode = Self.makeCode()
        defaults.set(pairingCode, forKey: Keys.pairingCode)
        failures = [:]
        RemotePush.shared.forgetAll()
        RemoteLogin.shared.signOutEverywhere()
    }

    /// A device link: opening it pairs the device and is where it starts
    /// from when added to a Home Screen.
    func pairingURL(for address: Address) -> String {
        "\(address.base)/p/\(pairingCode)"
    }

    var statusLine: String {
        if let problem { return problem }
        guard listening else { return "Starting…" }
        if let lastSeen, Date().timeIntervalSince(lastSeen) < 30 { return "On — a device is connected" }
        return "On — listening on port \(port)"
    }

    // MARK: - Server

    private func apply() {
        if enabled, store != nil {
            if server == nil { startServer() }
        } else {
            server?.stop()
            server = nil
            listening = false
            problem = nil
        }
        holdAwake()
    }

    private func startServer() {
        problem = nil
        do {
            let server = try RemoteServer(port: port) { request, reply in
                DispatchQueue.main.async {
                    let response = RemoteAPI.respond(to: request, remote: self)
                    if let later = response.later { later(reply) } else { reply(response) }
                }
            }
            server.start { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listening = true
                    self.problem = nil
                case .failed(let error):
                    self.listening = false
                    self.problem = Self.explain(error)
                    self.server?.stop()
                    self.server = nil
                case .cancelled:
                    self.listening = false
                default:
                    break
                }
            }
            server.allowLocalNetwork = allowLocalNetwork
            self.server = server
        } catch {
            problem = "Could not start: \(error.localizedDescription)"
        }
    }

    private static func explain(_ error: NWError) -> String {
        if case .posix(let code) = error, code == .EADDRINUSE {
            return "Port 7861 is taken — is another ClaudeHub (Beta?) serving it?"
        }
        return "Stopped: \(error.localizedDescription)"
    }

    /// Without this, macOS naps an app nobody is looking at, and its clock —
    /// the one that reads the status dots and sends the notifications — slows
    /// to a crawl.
    private func holdAwake() {
        if let activity = awakeActivity {
            ProcessInfo.processInfo.endActivity(activity)
            awakeActivity = nil
        }
        guard enabled else { return }
        awakeActivity = ProcessInfo.processInfo.beginActivity(
            options: keepAwake ? .userInitiated : .userInitiatedAllowingIdleSystemSleep,
            reason: "Remote access to Claude sessions")
    }

    // MARK: - Pairing

    /// Nil when the request may go on; the refusal otherwise.
    ///
    /// The pairing code comes as a header from the web app, or as the cookie
    /// its device link set. From anywhere but this Mac itself, a signed-in
    /// session is needed too once two-step login is on; `signingIn` is the
    /// one request that may come without one.
    ///
    /// Behind the bridge everything a stranger gets is a bare 404, the same
    /// as for a host that does not exist: no login page, nothing to probe.
    func authorize(_ request: HTTPRequest, signingIn: Bool = false) -> HTTPResponse? {
        let now = Date()
        let key = Self.clientKey(request)
        let hidden = Self.isBridge(request)
        // The API takes the code from the header only: a cookie alone would
        // let another page on this host send requests in the device's name.
        guard let given = request.headers["x-claudehub-code"], Self.same(given, pairingCode) else {
            if request.headers["x-claudehub-code"] != nil { Self.count(key, in: &failures, now: now) }
            if Self.isLocked(key, in: &failures, now: now) {
                return hidden ? .notFound : .error("Too many wrong pairing codes. Try again in ten minutes.", status: 429)
            }
            return hidden ? .notFound : .error("Not paired", status: 401)
        }
        if hidden, !RemoteLogin.shared.isEnabled {
            return .error("Two-step login is not set up on the Mac, so the public address stays shut.", status: 403)
        }
        if RemoteLogin.shared.isEnabled, !signingIn, !Self.isLocal(request),
           !RemoteLogin.shared.isValid(session: request.headers["x-claudehub-session"]) {
            return .error("Enter the code from your authenticator.", status: 401, extra: ["code": "login"])
        }
        lastSeen = now
        return nil
    }

    /// Whether a device link's code, or its cookie, is right, for the page
    /// and its files. A missing one is no attempt at all and is not counted:
    /// browsers fetch the manifest and the icon without cookies.
    func isPaired(_ request: HTTPRequest, code: String?) -> Bool {
        guard let code, !code.isEmpty else { return false }
        if Self.same(code, pairingCode) { return true }
        let key = Self.clientKey(request)
        Self.count(key, in: &failures, now: Date())
        return false
    }

    /// Whether a device's cookie still holds today's code, without counting
    /// it as an attempt: for the files a paired page asks for on its own.
    func holdsCurrentCode(_ code: String?) -> Bool {
        guard let code, !code.isEmpty else { return false }
        return Self.same(code, pairingCode)
    }

    /// Signs a paired device in with a code from the authenticator: a new
    /// session, or nil. Five wrong codes lock that address out for ten
    /// minutes; ten wrong ones from anywhere within an hour pause sign-in for
    /// an hour and say so on your devices.
    func signIn(_ request: HTTPRequest, code: String) -> String? {
        let key = Self.clientKey(request)
        let now = Date()
        if let paused = signInPausedUntil, paused > now { return nil }
        guard !Self.isLocked(key, in: &loginFailures, now: now, limit: 5) else { return nil }
        guard let session = RemoteLogin.shared.signIn(code: code) else {
            Self.count(key, in: &loginFailures, now: now)
            recentWrongCodes = recentWrongCodes.filter { now.timeIntervalSince($0) < 3600 } + [now]
            if recentWrongCodes.count >= 10 {
                signInPausedUntil = now.addingTimeInterval(3600)
                recentWrongCodes = []
                RemotePush.shared.send(title: "Sign-in paused",
                                       body: "Ten wrong two-step codes in an hour. Nobody can sign in for the next hour.",
                                       tab: nil, urgent: true)
                if ntfyTarget != nil {
                    publish(title: "Sign-in paused", message: "Ten wrong two-step codes in an hour.",
                            priority: 5, tags: ["warning"])
                }
            }
            return nil
        }
        loginFailures[key] = nil
        return session
    }

    private static func isLocked(_ key: String, in table: inout [String: (count: Int, since: Date)],
                                 now: Date, limit: Int = 10) -> Bool {
        guard let record = table[key] else { return false }
        if now.timeIntervalSince(record.since) > 600 {
            table[key] = nil
            return false
        }
        return record.count >= limit
    }

    private static func count(_ key: String, in table: inout [String: (count: Int, since: Date)], now: Date) {
        // A table that only grows is memory anyone can fill with made-up
        // addresses: past a size, forget what is older than the lockout.
        if table.count > 2000 {
            table = table.filter { now.timeIntervalSince($0.value.since) < 600 }
        }
        var record = table[key] ?? (0, now)
        record.count += 1
        record.since = now
        table[key] = record
    }

    /// Set by the bridge's proxy on every request it passes on, overwriting
    /// whatever a client sent. It only ever makes things stricter.
    static func isBridge(_ request: HTTPRequest) -> Bool {
        request.headers["x-claudehub-bridge"] == "1"
    }

    /// Who is asking, for counting wrong codes. Behind the bridge every
    /// request comes from the proxy, which passes the real address on.
    static func clientKey(_ request: HTTPRequest) -> String {
        // Only the bridge proxy — which reaches this Mac over Tailscale — gets
        // to name the real address; from anywhere else the header would let a
        // guesser pick a fresh one for every try.
        if isBridge(request), RemoteServer.isTailscale(client: request.client),
           let real = request.headers["x-real-ip"], !real.isEmpty {
            return "bridge " + real
        }
        return request.client
    }

    /// This Mac itself, not something a proxy on it (Tailscale Serve) passed on.
    static func isLocal(_ request: HTTPRequest) -> Bool {
        let loopback = request.client == "127.0.0.1" || request.client == "::1"
        let proxied = ["x-forwarded-for", "x-real-ip", "x-forwarded-host", "tailscale-user-login",
                       "x-claudehub-bridge"].contains { request.headers[$0] != nil }
        return loopback && !proxied
    }

    static func cookie(_ name: String, in request: HTTPRequest) -> String? {
        guard let header = request.headers["cookie"] else { return nil }
        for part in header.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2, pair[0] == name { return pair[1] }
        }
        return nil
    }

    private static func makeCode() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Compares in constant time, so how long a wrong code takes to refuse
    /// says nothing about how much of it was right.
    private static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var difference: UInt8 = 0
        for index in x.indices { difference |= x[index] ^ y[index] }
        return difference == 0
    }

    // MARK: - Keeping what a device sees current

    /// The sidebar rescans when the window comes forward, which nobody does
    /// while away from the desk; a device asking is the next best moment.
    func refreshSessionsIfStale() {
        guard let store else { return }
        if let last = lastSessionsRefresh, Date().timeIntervalSince(last) < 60 { return }
        lastSessionsRefresh = Date()
        store.refresh()
    }

    /// Limits are polled only while the window is in front, for the same reason.
    func refreshLimitsIfStale() {
        guard let accounts else { return }
        if let last = lastLimitsRefresh, Date().timeIntervalSince(last) < 180 { return }
        lastLimitsRefresh = Date()
        accounts.refreshLimits(force: true)
    }

    func transcriptURL(for sessionID: String) -> URL? {
        if let known = transcripts[sessionID], FileManager.default.fileExists(atPath: known.path) {
            return known
        }
        let found = TerminalManager.transcriptURL(for: sessionID)
        transcripts[sessionID] = found
        return found
    }

    func noteViewed(_ tabID: String) {
        viewedAt[tabID] = Date()
    }

    // MARK: - Notifications on the phone

    /// Called when a session's answer lands.
    func sessionFinished(_ tabID: String, title: String?, after seconds: TimeInterval) {
        guard seconds >= 30 else { return }
        notify(about: tabID, title: "Finished", message: title ?? "Claude session", priority: 3,
               tags: ["white_check_mark"])
    }

    /// Called when a session stops to ask: a permission prompt, a question.
    func sessionNeedsInput(_ tabID: String, title: String?) {
        notify(about: tabID, title: "Needs you", message: title ?? "Claude session", priority: 4,
               tags: ["raising_hand"])
    }

    /// sudo waits for your password, or gpg for the card's PIN: worth a buzz
    /// when you are away.
    func sudoRequested(_ tabID: String, title: String?, command: String, pin: Bool = false) {
        notify(about: tabID, title: pin ? "PIN needed" : "Password needed",
               message: "\(title ?? "Claude") · \(command)", priority: 5, tags: ["key"])
    }

    func sendTestNotification() {
        publish(title: "ClaudeHub", message: "Notifications from ClaudeHub reach this phone.",
                priority: 3, tags: ["iphone"])
    }

    /// Sends a test to every device that turned notifications on in the web app.
    func sendTestPush() {
        RemotePush.shared.send(title: "ClaudeHub", body: "Notifications from ClaudeHub reach this device.",
                               tab: nil, urgent: false)
    }

    /// Only while you are away from this Mac: at the desk, the dots and the
    /// banners already say it, and a phone buzzing along is noise.
    ///
    /// To the web app's own notifications, and to ntfy when a topic is set.
    private func notify(about tabID: String, title: String, message: String, priority: Int, tags: [String]) {
        guard enabled, Self.secondsSinceInput > 120 else { return }
        if let viewed = viewedAt[tabID], Date().timeIntervalSince(viewed) < 15 { return }
        if RemotePush.shared.hasSubscribers {
            RemotePush.shared.send(title: title, body: message, tab: tabID, urgent: priority >= 4)
        }
        if ntfyTarget != nil {
            publish(title: title, message: message, priority: priority, tags: tags)
        }
    }

    var ntfyTarget: (server: URL, topic: String)? {
        let raw = ntfyTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if let url = URL(string: raw), let scheme = url.scheme, scheme.hasPrefix("http"), let host = url.host {
            let topic = url.lastPathComponent
            guard !topic.isEmpty, topic != "/" else { return nil }
            var server = URLComponents()
            server.scheme = scheme
            server.host = host
            server.port = url.port
            return server.url.map { ($0, topic) }
        }
        guard raw.range(of: #"^[A-Za-z0-9_-]{1,64}$"#, options: .regularExpression) != nil,
              let server = URL(string: "https://ntfy.sh") else { return nil }
        return (server, raw)
    }

    private func publish(title: String, message: String, priority: Int, tags: [String]) {
        guard let target = ntfyTarget else { return }
        var request = URLRequest(url: target.server)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "topic": target.topic, "title": title, "message": message,
            "priority": priority, "tags": tags,
        ])
        URLSession.shared.dataTask(with: request).resume()
    }

    /// How long since anyone touched this Mac's keyboard, mouse or trackpad.
    private static var secondsSinceInput: TimeInterval {
        let kinds: [CGEventType] = [.keyDown, .flagsChanged, .mouseMoved, .leftMouseDown,
                                    .rightMouseDown, .leftMouseDragged, .scrollWheel]
        return kinds
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }
            .min() ?? 0
    }

    // MARK: - Where this Mac can be reached

    /// The Mac's name as Sharing settings show it. Not `Host.current()`, which
    /// can sit for seconds on a name lookup.
    static var computerName: String {
        SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
    }

    struct Address: Identifiable, Hashable {
        let host: String
        let kind: String
        /// `http://host:port`, or the `https://` address Tailscale Serve gives.
        var base: String
        var id: String { base }
        /// Only an HTTPS page may receive notifications.
        var isSecure: Bool { base.hasPrefix("https://") }
    }

    /// Tailscale first — it works from anywhere — then this network, then any
    /// other VPN this Mac is on.
    static func addresses() -> [Address] {
        let tailscaleHere = hasTailscale
        var tailscale: [Address] = []
        var local: [Address] = []
        var otherVPNs: [Address] = []
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(pointer) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            let bytes = ip.split(separator: ".").compactMap { UInt8($0) }
            if RemoteServer.isTailscale(v4: bytes) {
                // The range is shared address space: WireGuard and other VPNs
                // hand out the same 100.x addresses Tailscale does.
                if tailscaleHere {
                    tailscale.append(Address(host: ip, kind: "Tailscale — works from anywhere",
                                             base: "http://\(ip):7861"))
                } else {
                    otherVPNs.append(Address(host: ip, kind: "VPN — only devices on that VPN",
                                             base: "http://\(ip):7861"))
                }
            } else if shared.allowLocalNetwork, RemoteServer.isPrivate(v4: bytes) {
                local.append(Address(host: ip, kind: "This network only", base: "http://\(ip):7861"))
            }
        }
        if shared.allowLocalNetwork, let name = SCDynamicStoreCopyLocalHostName(nil) as String? {
            local.insert(Address(host: "\(name).local", kind: "This network only",
                                 base: "http://\(name).local:7861"), at: 0)
        }
        // Tailscale Serve in front of this port: HTTPS on the tailnet, with a
        // real certificate, which is what notifications need.
        let served = servedOverHTTPS().map {
            Address(host: $0, kind: "Tailscale HTTPS — anywhere, with notifications", base: "https://\($0)")
        }
        var publicAddress: [Address] = []
        let configured = shared.publicURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let url = URL(string: configured), url.scheme == "https", let host = url.host {
            publicAddress.append(Address(host: host, kind: "Public bridge — anywhere, no VPN",
                                         base: "https://\(host)"))
        }
        return publicAddress + (served.map { [$0] } ?? []) + tailscale + local + otherVPNs
    }

    /// The Tailscale command line, inside the app (App Store or standalone).
    static let tailscaleCLI = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

    /// The `*.ts.net` name Tailscale Serve answers on for this port, if it does.
    private static func servedOverHTTPS() -> String? {
        guard let output = runTailscale(["serve", "status", "--json"]),
              let json = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any],
              let web = json["Web"] as? [String: Any] else { return nil }
        for (hostPort, value) in web {
            let handlers = (value as? [String: Any])?["Handlers"] as? [String: Any] ?? [:]
            let proxies = handlers.values.compactMap { ($0 as? [String: Any])?["Proxy"] as? String }
            guard proxies.contains(where: { $0.hasSuffix(":7861") }) else { continue }
            let host = hostPort.split(separator: ":").first.map(String.init) ?? hostPort
            return host.hasSuffix(".") ? String(host.dropLast()) : host
        }
        return nil
    }

    /// Puts this port behind Tailscale Serve. Its answer when that cannot be
    /// done yet — a tailnet that has not allowed Serve hands back the link
    /// that allows it.
    static func serveOverHTTPS() -> String {
        guard FileManager.default.isExecutableFile(atPath: tailscaleCLI) else {
            return "Tailscale is not installed on this Mac."
        }
        let output = runTailscale(["serve", "--bg", "7861"], timeout: 15)
            .flatMap { String(data: $0, encoding: .utf8) }?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return output?.nonEmpty ?? "Tailscale did not answer."
    }

    /// Runs the Tailscale CLI and gives back what it printed, or nil when it
    /// is not installed or did not finish in time. Without `errors`, only
    /// what it printed to stdout: a warning on stderr would spoil its JSON.
    static func runTailscale(_ arguments: [String], timeout: TimeInterval = 4,
                             errors: Bool = true) -> Data? {
        guard FileManager.default.isExecutableFile(atPath: tailscaleCLI) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tailscaleCLI)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errors ? pipe : FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline.cancel()
        return data
    }

    /// Whether the Tailscale app is installed: the App Store build or the
    /// standalone one.
    private static var hasTailscale: Bool {
        ["io.tailscale.ipn.macos", "io.tailscale.ipn.macsys"].contains {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
        }
    }
}

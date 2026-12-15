import AppKit
import CryptoKit
import Darwin
import SwiftUI

/// sudo's password, asked of you instead of a terminal Claude does not have.
///
/// Every command Claude runs is without a terminal, so `sudo` in one used to
/// fail, and Claude would fall back on asking you to paste a `!` line or put
/// up a dialog of its own — both only of use at the Mac. Sessions started
/// here get `SUDO_ASKPASS` pointing at a small helper (and `DISPLAY`, which
/// is what makes sudo use it without `-A`). The helper connects to this
/// class, and you are asked here: in a panel on the Mac, and in the web app,
/// with a notification when you are away. Whichever answers first wins.
///
/// What you are asked for is checked from this side, not taken from the
/// helper's word: the process on the other end of the socket must be the
/// bundled helper, its parent must be `/usr/bin/sudo`, and that sudo must run
/// under a conversation this app started. The command shown is read from
/// sudo's own arguments. The password is never stored or logged, and from
/// the web app it arrives sealed for this Mac, so the bridge in between sees
/// only ciphertext.
///
/// A smartcard's PIN is asked the same way, so a commit can be signed while
/// you are at another computer and the card is in this Mac. gpg-agent is set
/// to use the bundled pinentry, which passes everything to pinentry-mac but a
/// PIN question from a session here (sessions carry PINENTRY_USER_DATA). That
/// question is taken only from the bundled pinentry, run by gpg-agent, for a
/// gpg that runs under the conversation named; the command shown is what
/// started that gpg. Anything else is turned down, and pinentry-mac asks.
final class SudoAsk: ObservableObject {
    static let shared = SudoAsk()

    enum Kind: String { case sudo, pin }

    struct Request: Identifiable {
        let id: String
        let tabID: String
        let kind: Kind
        let command: String
        /// For a PIN: what gpg-agent says about it (which card), and the
        /// error of a previous try.
        let detail: String
        let error: String
        let since: Date
        /// The web app seals its answer to this, so only this Mac can open it.
        let key: P256.KeyAgreement.PrivateKey
        fileprivate let client: Int32
        fileprivate var watch: DispatchSourceRead?
    }

    @Published private(set) var requests: [Request] = []
    private var panels: [String: NSPanel] = [:]
    private var closeObservers: [String: NSObjectProtocol] = [:]

    private let token: String
    private let socketPath: String
    private var listening = false
    private static let timeout: TimeInterval = 5 * 60

    private init() {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        token = Data(bytes).base64EncodedString()
        // One socket per app: the Beta runs beside the stable one.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClaudeHub", isDirectory: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let name = Bundle.main.bundleIdentifier?.hasSuffix(".beta") == true ? "askpass-beta.sock" : "askpass.sock"
        socketPath = support.appendingPathComponent(name).path
    }

    /// The bundled helper, or the one next to this binary in a `swift build`.
    private lazy var helperPath: String? = {
        let fm = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin/claudehub-askpass").path,
           fm.isExecutableFile(atPath: bundled) { return bundled }
        if let built = Bundle.main.executableURL?.deletingLastPathComponent()
            .appendingPathComponent("ClaudeHubAskpass").path, fm.isExecutableFile(atPath: built) { return built }
        return nil
    }()

    /// The bundled pinentry, or the one next to this binary in a `swift build`.
    /// gpg-agent's `pinentry-program` points at it (see README).
    private lazy var pinentryPath: String? = {
        let fm = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin/claudehub-pinentry").path,
           fm.isExecutableFile(atPath: bundled) { return bundled }
        if let built = Bundle.main.executableURL?.deletingLastPathComponent()
            .appendingPathComponent("ClaudeHubPinentry").path, fm.isExecutableFile(atPath: built) { return built }
        return nil
    }()

    /// What a conversation's process needs for sudo to ask here. Empty when
    /// there is no helper or nothing listening: sudo then behaves as before.
    func environment(for tabID: String) -> [String: String] {
        startIfNeeded()
        guard listening, let helperPath else { return [:] }
        var env = [
            "SUDO_ASKPASS": helperPath,
            "DISPLAY": ProcessInfo.processInfo.environment["DISPLAY"] ?? ":0",
            "CLAUDEHUB_ASKPASS_SOCKET": socketPath,
            "CLAUDEHUB_ASKPASS_TOKEN": token,
            "CLAUDEHUB_TAB": tabID,
        ]
        // gpg hands this to gpg-agent, gpg-agent to the pinentry: a card's
        // PIN is then asked here too. Harmless while gpg-agent uses another.
        if pinentryPath != nil { env["PINENTRY_USER_DATA"] = "claudehub:\(tabID):\(token):\(socketPath)" }
        return env
    }

    func request(for tabID: String) -> Request? { requests.first { $0.tabID == tabID } }

    // MARK: - Listening

    private func startIfNeeded() {
        guard !listening else { return }
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { close(fd); return }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        // Only you: the socket is made under a mask that leaves no one else in.
        let previous = umask(0o077)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(previous)
        guard bound == 0, listen(fd, 8) == 0 else { close(fd); return }
        listening = true
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else {
                    if errno != EINTR { Thread.sleep(forTimeInterval: 0.5) }
                    continue
                }
                self?.receive(client)
            }
        }
    }

    /// On the listening thread: read the one line the helper sends, then
    /// decide on the main queue.
    private func receive(_ client: Int32) {
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSignal: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !data.contains(0x0A), data.count < 65536 {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        let peer = Self.peerPID(client)
        DispatchQueue.main.async { self.consider(data, from: client, peer: peer) }
    }

    private func consider(_ data: Data, from client: Int32, peer: pid_t?) {
        guard let line = data.split(separator: 0x0A).first,
              let request = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
              (request["token"] as? String) == token, let peer else {
            return refuse(client)
        }
        if request["kind"] as? String == Kind.pin.rawValue {
            return considerPIN(request, from: client, peer: peer)
        }
        guard let helperPath,
              Self.executable(of: peer) == Self.realPath(helperPath),
              let sudo = Self.parent(of: peer), Self.executable(of: sudo) == "/usr/bin/sudo",
              let tabID = owningTab(of: sudo) else {
            return answer(client, with: nil)
        }
        let command = Self.arguments(of: sudo).map(Self.withoutSudoOptions) ?? "an unknown command"
        ask(.sudo, in: tabID, command: command, detail: "", error: "", client: client)
    }

    /// A card's PIN, for a gpg in one of the conversations here: the bundled
    /// pinentry asks, gpg-agent runs it, and the gpg it names runs under the
    /// conversation it names. Turned down otherwise, and pinentry-mac asks.
    private func considerPIN(_ request: [String: Any], from client: Int32, peer: pid_t) {
        guard let pinentryPath,
              Self.executable(of: peer) == Self.realPath(pinentryPath),
              let agent = Self.parent(of: peer),
              Self.executable(of: agent).map({ ($0 as NSString).lastPathComponent }) == "gpg-agent",
              let tabID = request["tab"] as? String,
              let gpg = (request["client"] as? Int).map({ pid_t($0) }), gpg > 1,
              let gpgPath = Self.executable(of: gpg),
              ["gpg", "gpg2"].contains((gpgPath as NSString).lastPathComponent),
              owningTab(of: gpg) == tabID else {
            return refuse(client)
        }
        // What started gpg says what is signed: `git commit …`, `sops -d …`.
        // A shell says nothing (Claude's own wrapper): then gpg's own line.
        let shells: Set<String> = ["zsh", "bash", "sh", "dash", "fish"]
        let caller = Self.parent(of: gpg).flatMap { parent in
            Self.executable(of: parent).map { ($0 as NSString).lastPathComponent }
                .flatMap { shells.contains($0) ? nil : Self.arguments(of: parent) }
        }
        let command = caller ?? Self.arguments(of: gpg) ?? "gpg"
        ask(.pin, in: tabID, command: command,
            detail: (request["description"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            error: request["error"] as? String ?? "", client: client)
    }

    private func ask(_ kind: Kind, in tabID: String, command: String, detail: String, error: String,
                     client: Int32) {
        let id = UUID().uuidString
        var entry = Request(id: id, tabID: tabID, kind: kind, command: command, detail: detail, error: error,
                            since: Date(), key: P256.KeyAgreement.PrivateKey(), client: client)
        // sudo stopped — Esc, a timeout on Claude's side: the question is gone too.
        let watch = DispatchSource.makeReadSource(fileDescriptor: client, queue: .main)
        watch.setEventHandler { [weak self] in
            var byte: UInt8 = 0
            if recv(client, &byte, 1, MSG_PEEK) <= 0 { self?.finish(id, password: nil) }
        }
        watch.resume()
        entry.watch = watch
        requests.append(entry)
        TerminalManager.shared.noteSudo()
        showPanel(for: entry)
        RemoteAccess.shared.sudoRequested(tabID, title: TerminalManager.shared.tabTitles[tabID], command: command,
                                          pin: kind == .pin)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.timeout) { [weak self] in
            self?.finish(id, password: nil)
        }
    }

    /// The conversation sudo was started from: one of its ancestors is the
    /// `claude` process of a tab here.
    private func owningTab(of pid: pid_t) -> String? {
        var current = pid
        for _ in 0..<12 {
            guard let up = Self.parent(of: current), up > 1 else { return nil }
            if let tab = TerminalManager.shared.tab(runningProcess: up) { return tab }
            current = up
        }
        return nil
    }

    // MARK: - Answering

    /// The password from the panel, or nil to refuse.
    func finish(_ id: String, password: String?) {
        guard let index = requests.firstIndex(where: { $0.id == id }) else { return }
        let request = requests.remove(at: index)
        request.watch?.cancel()
        answer(request.client, with: password)
        if let observer = closeObservers.removeValue(forKey: id) { NotificationCenter.default.removeObserver(observer) }
        panels.removeValue(forKey: id)?.close()
        TerminalManager.shared.noteSudo()
    }

    /// From the web app: the password sealed to this request's key.
    func finish(_ id: String, sealed: [String: Any]) -> Bool {
        guard let request = requests.first(where: { $0.id == id }),
              let epk = (sealed["epk"] as? String).flatMap(Self.base64url),
              let iv = (sealed["iv"] as? String).flatMap(Self.base64url),
              let data = (sealed["data"] as? String).flatMap(Self.base64url), data.count > 16,
              let theirs = try? P256.KeyAgreement.PublicKey(x963Representation: epk),
              let shared = try? request.key.sharedSecretFromKeyAgreement(with: theirs),
              let nonce = try? AES.GCM.Nonce(data: iv),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: data.dropLast(16), tag: data.suffix(16)) else {
            return false
        }
        let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(id.utf8),
                                                 sharedInfo: Data("claudehub-sudo".utf8), outputByteCount: 32)
        guard let plain = try? AES.GCM.open(box, using: key), let password = String(data: plain, encoding: .utf8) else {
            return false
        }
        finish(id, password: password)
        return true
    }

    /// Not a question this app takes: the pinentry then lets pinentry-mac ask.
    private func refuse(_ client: Int32) {
        var data = (try? JSONSerialization.data(withJSONObject: ["refused": true])) ?? Data()
        data.append(0x0A)
        _ = data.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
        close(client)
    }

    private func answer(_ client: Int32, with password: String?) {
        let reply: [String: Any] = password.map { ["password": $0] } ?? ["cancel": true]
        if var data = try? JSONSerialization.data(withJSONObject: reply) {
            data.append(0x0A)
            _ = data.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
        }
        close(client)
    }

    /// The public half of a request's key, as the web app imports it.
    static func publicKey(of request: Request) -> String {
        request.key.publicKey.x963Representation.base64EncodedString()
    }

    // MARK: - On the Mac

    private func showPanel(for request: Request) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 260),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = request.kind == .pin ? "Card PIN" : "Administrator password"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        let title = TerminalManager.shared.tabTitles[request.tabID] ?? "A Claude session"
        panel.contentView = NSHostingView(rootView: SudoPanelView(
            session: title, kind: request.kind, command: request.command, detail: request.detail, error: request.error,
            allow: { [weak self] password in self?.finish(request.id, password: password) },
            refuse: { [weak self] in self?.finish(request.id, password: nil) }))
        panel.center()
        // Closing the window is saying no.
        closeObservers[request.id] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: panel, queue: .main) { [weak self] _ in
            self?.finish(request.id, password: nil)
        }
        panels[request.id] = panel
        if NSApp.isActive {
            panel.makeKeyAndOrderFront(nil)
        } else {
            // Not taking the keyboard from whatever you are typing in.
            panel.orderFrontRegardless()
            NSApp.requestUserAttention(.criticalRequest)
        }
    }

    // MARK: - Processes

    private static func peerPID(_ socket: Int32) -> pid_t? {
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        // SOL_LOCAL, LOCAL_PEERPID
        guard getsockopt(socket, 0, 0x002, &pid, &length) == 0, pid > 0 else { return nil }
        return pid
    }

    static func parent(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let parent = info.kp_eproc.e_ppid
        return parent > 0 ? parent : nil
    }

    private static func executable(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(cString: buffer) : nil
    }

    /// The path with every link followed, the way the kernel names a running
    /// program. (Foundation's own version drops a leading /private.)
    private static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The process's command line. sudo runs as root, and its arguments are
    /// closed to an ordinary process; `/bin/ps` may read them, so it is asked.
    private static func arguments(of pid: pid_t) -> String? {
        if let direct = procArguments(of: pid) { return direct }
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-ww", "-o", "args=", "-p", String(pid)]
        let pipe = Pipe()
        ps.standardOutput = pipe
        ps.standardError = FileHandle.nullDevice
        guard (try? ps.run()) != nil else { return nil }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        let line = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : line
    }

    private static func procArguments(of pid: pid_t) -> String? {
        var argmax: Int32 = 0
        var argmaxSize = MemoryLayout<Int32>.size
        var argmaxMib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&argmaxMib, 2, &argmax, &argmaxSize, nil, 0) == 0, argmax > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = Int(argmax)
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = 4
        while index < size, buffer[index] != 0 { index += 1 }   // the executable's path
        while index < size, buffer[index] == 0 { index += 1 }   // padding
        var args: [String] = []
        while args.count < argc, index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            args.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return args.isEmpty ? nil : args.joined(separator: " ")
    }

    /// "sudo -k dd if=…" reads as "dd if=…": what will run is what matters.
    private static func withoutSudoOptions(_ line: String) -> String {
        var words = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        if let first = words.first, first == "sudo" || first.hasSuffix("/sudo") { words.removeFirst() }
        let withValue: Set<String> = ["-u", "-g", "-C", "-D", "-h", "-p", "-r", "-t", "-U", "-T", "-R"]
        while let word = words.first, word.hasPrefix("-") {
            words.removeFirst()
            if word == "--" { break }
            if withValue.contains(word) { _ = words.isEmpty ? nil : words.removeFirst() }
        }
        return words.isEmpty ? line : words.joined(separator: " ")
    }

    private static func base64url(_ text: String) -> Data? {
        var base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base.count % 4 != 0 { base += "=" }
        return Data(base64Encoded: base)
    }
}

/// The Mac's question: which session, what it will run, the password. Or,
/// for a card: what started gpg, which card, the PIN.
private struct SudoPanelView: View {
    let session: String
    let kind: SudoAsk.Kind
    let command: String
    let detail: String
    let error: String
    let allow: (String) -> Void
    let refuse: () -> Void
    @State private var password = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(kind == .pin ? "Claude wants to use your card" : "Claude wants to run this as administrator")
                .font(.headline)
            Text(session)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ScrollView {
                Text(command)
                    .font(.system(size: 12).monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 90)
            .padding(8)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if !error.isEmpty {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            SecureField(kind == .pin ? "PIN of the card" : "Password of this Mac", text: $password)
                .focused($focused)
                .onSubmit { if !password.isEmpty { allow(password) } }
            HStack {
                Spacer()
                Button("Don't Allow", role: .cancel, action: refuse)
                    .keyboardShortcut(.cancelAction)
                Button("Allow") { allow(password) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 480)
        .onAppear { focused = true }
    }
}

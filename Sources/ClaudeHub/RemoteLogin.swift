import CryptoKit
import Foundation

/// The second lock on Remote Access: a six-digit code from an authenticator
/// (TOTP, RFC 6238), asked once per device and then remembered for 30 days.
///
/// The pairing code says which device this is; the code from the
/// authenticator says it is you holding it. Both are needed from anywhere but
/// this Mac itself, and the public bridge is refused outright until this is
/// set up.
final class RemoteLogin: ObservableObject {
    static let shared = RemoteLogin()

    /// How long a device stays signed in.
    static let sessionLifetime: TimeInterval = 30 * 86_400

    @Published private(set) var isEnabled: Bool
    /// A secret shown for scanning that has not been confirmed with a code yet.
    @Published private(set) var pendingSecret: Data?
    @Published private(set) var sessionCount: Int = 0

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let secret = "remoteLoginTOTPSecret"
        static let sessions = "remoteLoginSessions"
        static let lastStep = "remoteLoginLastAcceptedStep"
    }
    private var secret: Data?
    /// Session token hashes and when each expires. Only hashes are kept, so
    /// what is stored here cannot be replayed as a session.
    private var sessions: [String: Double]
    /// The last time step a code was accepted for: a code works once.
    private var lastAcceptedStep: Int64 = 0

    private init() {
        secret = defaults.data(forKey: Keys.secret)
        isEnabled = secret != nil
        sessions = defaults.dictionary(forKey: Keys.sessions) as? [String: Double] ?? [:]
        lastAcceptedStep = Int64(defaults.integer(forKey: Keys.lastStep))
        pruneSessions()
    }

    // MARK: - Setting up

    /// A fresh secret to scan; it only takes effect once a code from it is
    /// confirmed, so a half-finished setup locks nobody out.
    func beginSetup() {
        var bytes = [UInt8](repeating: 0, count: 20)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        pendingSecret = Data(bytes)
    }

    func cancelSetup() {
        pendingSecret = nil
    }

    /// The text authenticators read from the QR code.
    var pendingURI: String? {
        pendingSecret.map { secret in
            "otpauth://totp/ClaudeHub:Bridge?secret=\(Self.base32(secret))&issuer=ClaudeHub"
                + "&algorithm=SHA1&digits=6&period=30"
        }
    }

    var pendingSecretText: String? {
        pendingSecret.map { Self.base32($0) }
    }

    @discardableResult
    func confirmSetup(code: String) -> Bool {
        guard let pending = pendingSecret, Self.matches(code, secret: pending, now: Date()) != nil else {
            return false
        }
        secret = pending
        pendingSecret = nil
        defaults.set(pending, forKey: Keys.secret)
        isEnabled = true
        signOutEverywhere()
        return true
    }

    func disable() {
        secret = nil
        pendingSecret = nil
        defaults.removeObject(forKey: Keys.secret)
        isEnabled = false
        signOutEverywhere()
    }

    // MARK: - Signing in

    /// A new session for a device that gave a valid code, or nil.
    func signIn(code: String) -> String? {
        guard let secret, let step = Self.matches(code, secret: secret, now: Date()),
              step > lastAcceptedStep else { return nil }
        lastAcceptedStep = step
        // Kept, so a code used just before a restart cannot be used again after.
        defaults.set(Int(step), forKey: Keys.lastStep)
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token = RemotePush.base64url(Data(bytes))
        sessions[Self.hash(token)] = Date().addingTimeInterval(Self.sessionLifetime).timeIntervalSince1970
        saveSessions()
        return token
    }

    func isValid(session token: String?) -> Bool {
        guard let token, !token.isEmpty, let expiry = sessions[Self.hash(token)] else { return false }
        return expiry > Date().timeIntervalSince1970
    }

    func signOutEverywhere() {
        sessions = [:]
        saveSessions()
    }

    private func pruneSessions() {
        let now = Date().timeIntervalSince1970
        sessions = sessions.filter { $0.value > now }
        saveSessions()
    }

    private func saveSessions() {
        defaults.set(sessions, forKey: Keys.sessions)
        sessionCount = sessions.count
    }

    private static func hash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - TOTP (RFC 6238: HMAC-SHA1, 30 s steps, 6 digits)

    /// The time step the code belongs to, allowing one step either way for a
    /// clock that is a little off, or nil when it matches none.
    static func matches(_ code: String, secret: Data, now: Date) -> Int64? {
        let digits = code.filter(\.isNumber)
        guard digits.count == 6 else { return nil }
        let step = Int64(now.timeIntervalSince1970 / 30)
        for candidate in [step, step - 1, step + 1] where Self.code(secret: secret, step: candidate) == digits {
            return candidate
        }
        return nil
    }

    static func code(secret: Data, step: Int64) -> String {
        var counter = step.bigEndian
        let message = Data(bytes: &counter, count: 8)
        let mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: secret)))
        let offset = Int(mac[mac.count - 1] & 0x0f)
        let value = (UInt32(mac[offset] & 0x7f) << 24)
            | (UInt32(mac[offset + 1]) << 16)
            | (UInt32(mac[offset + 2]) << 8)
            | UInt32(mac[offset + 3])
        return String(format: "%06d", value % 1_000_000)
    }

    static func base32(_ data: Data) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var output = ""
        var buffer = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | Int(byte)
            bits += 8
            while bits >= 5 {
                output.append(alphabet[(buffer >> (bits - 5)) & 31])
                bits -= 5
            }
        }
        if bits > 0 { output.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return output
    }
}

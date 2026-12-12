import CryptoKit
import Foundation

/// Web Push to the remote web app: the notification a phone shows when a
/// session finishes or needs an answer, with the app closed.
///
/// The standard kind, sent through the browser's own push service (Apple's
/// for an iPhone home-screen app), so nothing else needs installing. It needs
/// the page on HTTPS, which Tailscale Serve gives it; on plain HTTP the
/// browser offers no push at all and the page says so.
///
/// Messages are encrypted for each device (RFC 8291) and signed with this
/// Mac's own VAPID key (RFC 8292): the push service carries them but cannot
/// read them.
final class RemotePush {
    static let shared = RemotePush()

    struct Subscription: Codable, Equatable {
        let endpoint: String
        let p256dh: String
        let auth: String
    }

    private let defaults = UserDefaults.standard
    private enum Keys {
        static let vapid = "remotePushVAPIDKey"
        static let subscriptions = "remotePushSubscriptions"
    }

    private(set) var subscriptions: [Subscription] {
        didSet {
            defaults.set(try? JSONEncoder().encode(subscriptions), forKey: Keys.subscriptions)
        }
    }

    private let vapidKey: P256.Signing.PrivateKey

    private init() {
        if let data = defaults.data(forKey: Keys.vapid),
           let key = try? P256.Signing.PrivateKey(rawRepresentation: data) {
            vapidKey = key
        } else {
            vapidKey = P256.Signing.PrivateKey()
            defaults.set(vapidKey.rawRepresentation, forKey: Keys.vapid)
        }
        if let data = defaults.data(forKey: Keys.subscriptions),
           let saved = try? JSONDecoder().decode([Subscription].self, from: data) {
            subscriptions = saved
        } else {
            subscriptions = []
        }
    }

    /// The key a browser needs to subscribe: it only accepts pushes signed
    /// with the matching private key.
    var publicKey: String {
        Self.base64url(vapidKey.publicKey.x963Representation)
    }

    var hasSubscribers: Bool { !subscriptions.isEmpty }

    func subscribe(_ subscription: Subscription) {
        guard Self.decode(subscription.p256dh)?.count == 65,
              Self.decode(subscription.auth)?.count == 16 else { return }
        subscriptions.removeAll { $0.endpoint == subscription.endpoint }
        subscriptions.append(subscription)
    }

    func unsubscribe(endpoint: String) {
        subscriptions.removeAll { $0.endpoint == endpoint }
    }

    /// A new pairing code locks devices out; their subscriptions go with it.
    func forgetAll() {
        subscriptions = []
    }

    /// Sends to every subscribed device, or only to `endpoint`.
    func send(title: String, body: String, tab: String?, urgent: Bool, to endpoint: String? = nil) {
        var message: [String: Any] = ["title": title, "body": body]
        if let tab { message["tab"] = tab }
        guard let payload = try? JSONSerialization.data(withJSONObject: message) else { return }
        for subscription in subscriptions where endpoint == nil || subscription.endpoint == endpoint {
            deliver(payload, to: subscription, urgent: urgent)
        }
    }

    private func deliver(_ payload: Data, to subscription: Subscription, urgent: Bool) {
        guard let url = URL(string: subscription.endpoint), url.scheme == "https",
              let body = try? Self.encrypt(payload, for: subscription),
              let jwt = try? vapidToken(for: url) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("aes128gcm", forHTTPHeaderField: "Content-Encoding")
        request.setValue("3600", forHTTPHeaderField: "TTL")
        request.setValue(urgent ? "high" : "normal", forHTTPHeaderField: "Urgency")
        request.setValue("vapid t=\(jwt), k=\(publicKey)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: request) { [weak self] _, response, _ in
            // Gone means the device unsubscribed or the app was removed from
            // the home screen: stop sending to it.
            guard let status = (response as? HTTPURLResponse)?.statusCode,
                  status == 404 || status == 410 else { return }
            DispatchQueue.main.async { self?.unsubscribe(endpoint: subscription.endpoint) }
        }.resume()
    }

    // MARK: - VAPID (RFC 8292)

    private func vapidToken(for endpoint: URL) throws -> String {
        guard let scheme = endpoint.scheme, let host = endpoint.host else { throw URLError(.badURL) }
        let header = try JSONSerialization.data(withJSONObject: ["typ": "JWT", "alg": "ES256"])
        let claims = try JSONSerialization.data(withJSONObject: [
            "aud": "\(scheme)://\(host)",
            "exp": Int(Date().timeIntervalSince1970) + 12 * 3600,
            // Who to contact about these pushes: the project, not a person.
            "sub": "https://github.com/glm-labs/ClaudeHub",
        ], options: .withoutEscapingSlashes)
        let signingInput = Self.base64url(header) + "." + Self.base64url(claims)
        let signature = try vapidKey.signature(for: Data(signingInput.utf8))
        return signingInput + "." + Self.base64url(signature.rawRepresentation)
    }

    // MARK: - Encryption (RFC 8291, aes128gcm from RFC 8188)

    static func encrypt(_ plaintext: Data, for subscription: Subscription,
                        salt: Data? = nil,
                        serverKey: P256.KeyAgreement.PrivateKey = P256.KeyAgreement.PrivateKey()) throws -> Data {
        guard let receiverBytes = decode(subscription.p256dh), let authSecret = decode(subscription.auth) else {
            throw CryptoKitError.incorrectParameterSize
        }
        let receiverKey = try P256.KeyAgreement.PublicKey(x963Representation: receiverBytes)
        let serverPublic = serverKey.publicKey.x963Representation
        let shared = try serverKey.sharedSecretFromKeyAgreement(with: receiverKey)

        // IKM from the ECDH secret, keyed with the device's auth secret.
        var keyInfo = Data("WebPush: info".utf8)
        keyInfo.append(0)
        keyInfo.append(receiverBytes)
        keyInfo.append(serverPublic)
        let ikm = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: authSecret,
                                                 sharedInfo: keyInfo, outputByteCount: 32)

        let salt = salt ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        var cekInfo = Data("Content-Encoding: aes128gcm".utf8)
        cekInfo.append(0)
        var nonceInfo = Data("Content-Encoding: nonce".utf8)
        nonceInfo.append(0)
        let cek = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: cekInfo, outputByteCount: 16)
        let nonce = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: nonceInfo, outputByteCount: 12)

        // One record: the payload and the 0x02 that marks it the last one.
        var record = plaintext
        record.append(2)
        let sealed = try AES.GCM.seal(record, using: cek,
                                      nonce: AES.GCM.Nonce(data: nonce.withUnsafeBytes { Data($0) }))

        var body = salt
        body.append(contentsOf: [0x00, 0x00, 0x10, 0x00])      // record size 4096
        body.append(UInt8(serverPublic.count))
        body.append(serverPublic)
        body.append(sealed.ciphertext)
        body.append(sealed.tag)
        return body
    }

    // MARK: - base64url

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        return Data(base64Encoded: base64)
    }
}

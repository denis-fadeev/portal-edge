import CryptoKit
import Foundation

struct PortalWebPush {
    static let setupPage: URL? = {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "PortalWebPushSetupURL") as? String,
              let url = URL(string: value), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath.hasSuffix("/") == true else { return nil }
        return url
    }()

    struct Registration: Codable, Equatable {
        struct Subscription: Codable, Equatable {
            struct Keys: Codable, Equatable {
                let auth: String
                let p256dh: String
            }

            let endpoint: URL
            let keys: Keys
        }

        let page: URL
        let publicKey: String
        let subscription: Subscription
    }

    enum Failure: LocalizedError {
        case invalidRegistration, differentKey, noRegistration, expired, rejected(Int)

        var errorDescription: String? {
            switch self {
            case .invalidRegistration: "The iPhone sent an invalid web notification subscription."
            case .differentKey: "Turn off web notifications on this iPhone and enable them again."
            case .noRegistration: "Set up web notifications for your paired iPhone first."
            case .expired: "The iPhone subscription expired. Enable notifications again in the web app."
            case let .rejected(status): "Apple’s push service returned HTTP \(status)."
            }
        }
    }

    private struct PairedRegistration: Codable, Equatable {
        let peer: String
        let registration: Registration
        let privateKey: Data?
    }

    private struct Setup: Decodable {
        let registration: Registration
        let privateKey: String?
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private let directory: URL

    init(directory: URL = URL.applicationSupportDirectory
        .appendingPathComponent("Portal Edge/Web Push", isDirectory: true)) {
        self.directory = directory
    }

    private var registrationURL: URL { directory.appendingPathComponent("registration.json") }

    func configure(_ data: Data, peer: String) throws {
        guard data.count <= 4_096, let setup = try? JSONDecoder().decode(Setup.self, from: data) else {
            throw Failure.invalidRegistration
        }
        let registration = setup.registration
        guard let setupPage = Self.setupPage,
              registration.page == URL(string: "?receive", relativeTo: setupPage)?.absoluteURL,
              Self.validEndpoint(registration.subscription.endpoint),
              let secret = Data(base64URL: registration.subscription.keys.auth), secret.count == 16,
              let point = Data(base64URL: registration.subscription.keys.p256dh),
              (try? P256.KeyAgreement.PublicKey(x963Representation: point)) != nil else {
            throw Failure.invalidRegistration
        }
        let privateKey: Data?
        if let encodedKey = setup.privateKey {
            guard let rawKey = Data(base64URL: encodedKey), rawKey.count == 32 else { throw Failure.invalidRegistration }
            privateKey = rawKey
        } else {
            privateKey = nil
        }
        let key = try signingKey(privateKey)
        guard registration.publicKey == key.publicKey.x963Representation.base64URL else { throw Failure.differentKey }
        let entry = PairedRegistration(peer: peer, registration: registration, privateKey: privateKey)
        try save(JSONEncoder().encode(entry), to: registrationURL)
    }

    func isConfigured(for peer: String) -> Bool {
        savedRegistration()?.peer == peer
    }

    func remove(for peer: String) throws {
        guard isConfigured(for: peer) else { return }
        try FileManager.default.removeItem(at: registrationURL)
    }

    @MainActor
    func send(to peer: String, fileCount: Int? = nil) async throws {
        guard let entry = savedRegistration(), entry.peer == peer else { throw Failure.noRegistration }
        let registration = entry.registration
        let title: String
        let body: String
        if let fileCount {
            title = fileCount == 1 ? "Incoming file" : "\(fileCount) incoming files"
            body = "Tap here to receive"
        } else {
            title = "Test notification"
            body = "Web notifications are working."
        }
        let notification: [String: Any] = [
            "title": title, "body": body,
            "navigate": registration.page.absoluteString
        ]
        let message = try JSONSerialization.data(withJSONObject: ["web_push": 8030, "notification": notification])
        let request = try Self.request(for: registration, signingKey: signingKey(entry.privateKey), message: message)
        let (_, response) = try await URLSession.shared.data(for: request, delegate: NoRedirects())
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 201, 202: return
        case 404, 410:
            if savedRegistration() == entry { try remove(for: peer) }
            throw Failure.expired
        default: throw Failure.rejected(status)
        }
    }

    private func savedRegistration() -> PairedRegistration? {
        guard let data = try? Data(contentsOf: registrationURL) else { return nil }
        return try? JSONDecoder().decode(PairedRegistration.self, from: data)
    }

    private func signingKey(_ rawKey: Data?) throws -> P256.Signing.PrivateKey {
        if let rawKey { return try P256.Signing.PrivateKey(rawRepresentation: rawKey) }
        let url = directory.appendingPathComponent("vapid-key")
        do {
            return try P256.Signing.PrivateKey(rawRepresentation: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let key = P256.Signing.PrivateKey()
            try save(key.rawRepresentation, to: url)
            return key
        }
    }

    private func save(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func validHTTPS(_ url: URL) -> Bool {
        url.scheme == "https" && url.host != nil && url.user == nil && url.password == nil
    }

    private static func validEndpoint(_ endpoint: URL) -> Bool {
        validHTTPS(endpoint) && endpoint.host?.hasSuffix(".push.apple.com") == true &&
            (endpoint.port == nil || endpoint.port == 443) && endpoint.fragment == nil
    }

    static func request(for registration: Registration, signingKey: P256.Signing.PrivateKey,
                        message: Data, now: Date = .now) throws -> URLRequest {
        let subscription = registration.subscription
        let endpoint = subscription.endpoint
        guard validEndpoint(endpoint), let host = endpoint.host,
              let auth = Data(base64URL: subscription.keys.auth), auth.count == 16,
              let receiverKey = Data(base64URL: subscription.keys.p256dh) else {
            throw Failure.invalidRegistration
        }
        let header = Data(#"{"alg":"ES256","typ":"JWT"}"#.utf8).base64URL
        let claims = try JSONSerialization.data(withJSONObject: [
            "aud": "https://\(host)", "exp": Int(now.timeIntervalSince1970) + 3600,
            "sub": registration.page.absoluteString
        ])
        let unsignedToken = "\(header).\(claims.base64URL)"
        let signature = try signingKey.signature(for: Data(unsignedToken.utf8)).rawRepresentation.base64URL
        let publicKey = signingKey.publicKey.x963Representation.base64URL
        let salt = Data(SymmetricKey(size: .bits128).withUnsafeBytes { Array($0) })

        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("vapid t=\(unsignedToken).\(signature), k=\(publicKey)", forHTTPHeaderField: "Authorization")
        request.setValue("300", forHTTPHeaderField: "TTL")
        request.setValue("high", forHTTPHeaderField: "Urgency")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("aes128gcm", forHTTPHeaderField: "Content-Encoding")
        request.httpBody = try encrypt(message, to: receiverKey, auth: auth, salt: salt, sender: P256.KeyAgreement.PrivateKey())
        return request
    }

    // RFC 8291 Web Push key derivation and single-record RFC 8188 framing.
    static func encrypt(_ message: Data, to receiverKey: Data, auth: Data, salt: Data,
                        sender: P256.KeyAgreement.PrivateKey) throws -> Data {
        guard message.count <= 3993 else { throw Failure.invalidRegistration }
        let receiver = try P256.KeyAgreement.PublicKey(x963Representation: receiverKey)
        let senderKey = sender.publicKey.x963Representation
        let sharedSecret = try sender.sharedSecretFromKeyAgreement(with: receiver)
        let inputKey = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: auth,
            sharedInfo: Data("WebPush: info\0".utf8) + receiverKey + senderKey, outputByteCount: 32
        )
        let contentKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: inputKey, salt: salt,
                                              info: Data("Content-Encoding: aes128gcm\0".utf8), outputByteCount: 16)
        let nonceBytes = HKDF<SHA256>.deriveKey(inputKeyMaterial: inputKey, salt: salt,
                                              info: Data("Content-Encoding: nonce\0".utf8), outputByteCount: 12)
        let nonce = try nonceBytes.withUnsafeBytes { try AES.GCM.Nonce(data: $0) }
        let record = try AES.GCM.seal(message + Data([2]), using: contentKey, nonce: nonce)
        let recordSize = withUnsafeBytes(of: UInt32(4096).bigEndian) { Data($0) }
        return salt + recordSize + Data([UInt8(senderKey.count)]) + senderKey + record.ciphertext + record.tag
    }
}

private extension Data {
    init?(base64URL: String) {
        let value = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: value + String(repeating: "=", count: (4 - value.count % 4) % 4))
    }

    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

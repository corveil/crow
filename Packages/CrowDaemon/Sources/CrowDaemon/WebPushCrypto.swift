import Crypto
import Foundation

/// The cryptography of Web Push: who is sending (VAPID, RFC 8292) and a body
/// only the subscribed browser can read (RFC 8291). The push service between
/// them (Apple, Google, Mozilla) sees neither the text nor the session.
enum WebPushCrypto {
    struct BadKeys: Error {}

    /// Contact claim of the VAPID token. Push services require one, and Apple
    /// refuses a made-up address. The project's page, never the operator's email.
    static let subject = "https://github.com/corveil/crow"
    static let tokenLifetime: TimeInterval = 12 * 3600

    // MARK: - base64url

    static func base64URL(_ data: some DataProtocol) -> String {
        Data(data).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decodeBase64URL(_ text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "="))
        s += String(repeating: "=", count: (4 - s.count % 4) % 4)
        return Data(base64Encoded: s)
    }

    /// Whether a subscription's `p256dh` and `auth` can be encrypted to.
    static func areValid(p256dh: String, auth: String) -> Bool {
        guard let key = decodeBase64URL(p256dh), let secret = decodeBase64URL(auth) else { return false }
        return secret.count == 16 && (try? P256.KeyAgreement.PublicKey(x963Representation: key)) != nil
    }

    // MARK: - VAPID

    /// The `Authorization` header for one push to `endpoint`.
    static func authorization(
        endpoint: URL, key: P256.Signing.PrivateKey, now: Date = Date()
    ) throws -> String {
        guard let host = endpoint.host else { throw BadKeys() }
        struct Claims: Encodable {
            let aud: String
            let exp: Int
            let sub: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let claims = try encoder.encode(Claims(
            aud: "https://" + host, exp: Int(now.addingTimeInterval(tokenLifetime).timeIntervalSince1970),
            sub: subject))
        let signed = base64URL(Data(#"{"alg":"ES256","typ":"JWT"}"#.utf8)) + "." + base64URL(claims)
        let signature = try key.signature(for: Data(signed.utf8)).rawRepresentation
        return "vapid t=\(signed).\(base64URL(signature)), k=\(base64URL(key.publicKey.x963Representation))"
    }

    // MARK: - Encryption

    /// `plaintext` as one `aes128gcm` record. The sender key and salt are fresh
    /// per message; tests pass the RFC's.
    static func encrypt(
        _ plaintext: Data, p256dh: String, auth: String,
        senderKey: P256.KeyAgreement.PrivateKey = .init(),
        salt: Data = Data(PasswordHash.randomBytes(16))
    ) throws -> Data {
        guard let receiverBytes = decodeBase64URL(p256dh), let secret = decodeBase64URL(auth),
              secret.count == 16 else { throw BadKeys() }
        let receiver = try P256.KeyAgreement.PublicKey(x963Representation: receiverBytes)
        let sender = senderKey.publicKey.x963Representation
        let shared = try senderKey.sharedSecretFromKeyAgreement(with: receiver)

        let input = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: secret,
            sharedInfo: Data("WebPush: info\0".utf8) + receiverBytes + sender, outputByteCount: 32)
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: input, salt: salt,
            info: Data("Content-Encoding: aes128gcm\0".utf8), outputByteCount: 16)
        let nonce = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: input, salt: salt,
            info: Data("Content-Encoding: nonce\0".utf8), outputByteCount: 12)
            .withUnsafeBytes { Data($0) }

        // 0x02 marks the last record; this is the only one.
        let sealed = try AES.GCM.seal(plaintext + [2], using: key, nonce: AES.GCM.Nonce(data: nonce))
        // Header: salt, record size (4096, big endian), sender key length, sender key.
        return salt + [0, 0, 0x10, 0, UInt8(sender.count)] + sender + sealed.ciphertext + sealed.tag
    }
}

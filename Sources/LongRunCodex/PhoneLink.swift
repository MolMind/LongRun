// Shared by the Mac target and the native iPhone client.
import CryptoKit
import Foundation

public struct LinkDevice: Codable, Sendable, Equatable {
    public let name: String
    public let model: String
    public let system: String

    public init(name: String, model: String, system: String) {
        self.name = String(name.prefix(100))
        self.model = String(model.prefix(100))
        self.system = String(system.prefix(60))
    }

    public var valid: Bool {
        [name, model, system].allSatisfy {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 400
                && $0.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        }
    }
}

enum PhoneLink {
    enum Failure: Error { case invalid }
    static let scopes = ["session.read", "decision.submit", "session.control", "account.catalog", "pool.read", "pool.manage", "account.manage"]

    static func encode(_ value: Data) -> String {
        value.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ text: String) throws -> Data {
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)),
              encode(data) == text else { throw Failure.invalid }
        return data
    }

    static func json(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func dictionary(_ bytes: Data) throws -> [String: Any] {
        guard let result = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw Failure.invalid }
        return result
    }

    static func newScanKey() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { encode(Data($0)) }
    }

    // The QR secret is never uploaded to the relay. Bind proof to both device keys,
    // the short-lived invitation, the phone identity and all requested permissions.
    static func proof(key: String, request: [String: Any]) throws -> String {
        let raw = try decode(key)
        guard raw.count == 32 else { throw Failure.invalid }
        return encode(Data(HMAC<SHA256>.authenticationCode(for: try json(request), using: SymmetricKey(data: raw))))
    }

    static func validProof(key: String, request: [String: Any]) -> Bool {
        var fields = request
        guard let proof = fields.removeValue(forKey: "scanProof") as? String,
              let bytes = try? decode(proof), let value = try? json(fields),
              let raw = try? decode(key), raw.count == 32 else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(bytes, authenticating: value, using: SymmetricKey(data: raw))
    }

    private static func sessionKey(local: Curve25519.KeyAgreement.PrivateKey, peer: String,
                                   header: [String: Any]) throws -> SymmetricKey {
        guard let binding = header["pairingId"] as? String, let source = header["sourceDeviceId"] as? String,
            let target = header["targetDeviceId"] as? String else { throw Failure.invalid }
        let other = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: decode(peer))
        let secret = try local.sharedSecretFromKeyAgreement(with: other)
        return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(binding.utf8),
            sharedInfo: Data("LongRun/link/v1/\(source)/\(target)".utf8), outputByteCount: 32)
    }

    /// The relay checks the outer device signature and routes opaque data.
    /// The original signed application frame is verified again by the recipient.
    static func seal(_ signed: Data, local: Curve25519.KeyAgreement.PrivateKey,
                     peer: String, signer: Curve25519.Signing.PrivateKey) throws -> Data {
        var header = try dictionary(signed)
        let payload = header.removeValue(forKey: "payload") as? [String: Any]
        header.removeValue(forKey: "signature")
        let key = try sessionKey(local: local, peer: peer, header: header)
        let box = try AES.GCM.seal(signed, using: key, authenticating: json(header))
        guard let combined = box.combined else { throw Failure.invalid }
        var transport = ["sealed": encode(combined)]
        if let id = payload?["operationId"] as? String { transport["operationId"] = id }
        header["payload"] = transport
        header["signature"] = try encode(signer.signature(for: json(header)))
        return try json(header)
    }

    static func open(_ outer: Data, local: Curve25519.KeyAgreement.PrivateKey, peer: String,
                     signingPublicKey: String) throws -> Data {
        var header = try dictionary(outer)
        guard let signature = header.removeValue(forKey: "signature") as? String,
              try Curve25519.Signing.PublicKey(rawRepresentation: decode(signingPublicKey))
                .isValidSignature(decode(signature), for: json(header)),
              let payload = header.removeValue(forKey: "payload") as? [String: String],
              let sealed = payload["sealed"] else { throw Failure.invalid }
        let key = try sessionKey(local: local, peer: peer, header: header)
        let associated = try json(header)
        let inner = try AES.GCM.open(.init(combined: decode(sealed)), using: key, authenticating: associated)
        var fields = try dictionary(inner)
        let content = fields.removeValue(forKey: "payload") as? [String: Any]
        fields.removeValue(forKey: "signature")
        guard try json(fields) == associated, content?["operationId"] as? String == payload["operationId"]
        else { throw Failure.invalid }
        return inner
    }
}

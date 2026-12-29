import CryptoKit
import Foundation

enum Wire {
    static let maxBytes = 512 * 1024
    static let supported = [
        "snapshot.v1", "pairing-revoke.v1", "decision-receipt.v1", "account.catalog.v1", "pool.manage.v1", "account.manage.v1",
    ]

    /// v1 fixture encoding. Integer numbers only. UTC timestamps have whole-second precision.
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        guard data.count <= maxBytes else { throw ClientError.invalidFrame }
        return data
    }

    static func decode<T: Codable>(_ type: T.Type, from bytes: Data) throws -> T {
        guard bytes.count <= maxBytes else { throw ClientError.invalidFrame }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let value = try decoder.decode(type, from: bytes)
        // Reject ambiguous JSON, unknown fields, duplicate keys, and noncanonical signing input.
        guard try encode(value) == bytes else { throw ClientError.invalidFrame }
        return value
    }

    struct Header: Decodable { let type: String }

    static func type(of data: Data) throws -> String {
        guard data.count <= maxBytes else { throw ClientError.invalidFrame }
        return try JSONDecoder().decode(Header.self, from: data).type
    }

    static func nonce() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw ClientError.storage
        }
        return Data(bytes).base64URL
    }
}

struct Frame<Body: Codable>: Codable {
    var `protocol`: Int = 1
    var schemaVersion = 1
    let type: String
    var messageId = UUID().uuidString
    let tenantId: String
    let sourceDeviceId: String
    let targetDeviceId: String
    var pairingId: String?
    var pairingVersion: Int?
    var revocationVersion: Int?
    var scopeDigest: String?
    var connectionGeneration = 0
    var sequence = 0
    var sentAt = Date()
    var expiresAt = Date().addingTimeInterval(30)
    let payload: Body
    var signature: String?

    func signed(by key: Curve25519.Signing.PrivateKey) throws -> Data {
        var copy = self
        copy.signature = nil
        copy.signature = try key.signature(for: Wire.encode(copy)).base64URL
        return try Wire.encode(copy)
    }

    func verifySignature(key: String) throws {
        guard let signature else { throw ClientError.invalidFrame }
        let signingKey = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64URL: key))
        var copy = self
        copy.signature = nil
        guard try signingKey.isValidSignature(Data(base64URL: signature), for: Wire.encode(copy))
        else { throw ClientError.invalidFrame }
    }

    func validate(type: String, recipient: String, now: Date) throws {
        guard self.protocol == 1, schemaVersion == 1, self.type == type, messageId.isWireID,
            sourceDeviceId.isWireID, targetDeviceId == recipient, tenantId.isWireID,
            sentAt <= now.addingTimeInterval(30), expiresAt > now, expiresAt > sentAt,
            expiresAt.timeIntervalSince(sentAt) <= 60, expiresAt <= now.addingTimeInterval(60),
            sequence >= 0, sequence < Int.max, connectionGeneration >= 0
        else { throw ClientError.invalidFrame }
    }

    func validateRoute(_ binding: DeviceBinding, from source: String) throws {
        guard tenantId == binding.tenantId, sourceDeviceId == source, pairingId == binding.id,
            pairingVersion == binding.pairingVersion, revocationVersion == binding.revocationVersion,
            scopeDigest == binding.scopeDigest
        else { throw ClientError.invalidFrame }
    }
}

extension DeviceBinding {
    /// Only negotiate features the phone can use with this particular grant.
    var advertisedCapabilities: [String] {
        return Wire.supported.filter { name in
            switch name {
            case "decision-receipt.v1": management && (scopes.contains(.decisions) || scopes.contains(.controls))
            case "pool.manage.v1": management && scopes.contains(.editPools)
            case "account.manage.v1": management && scopes.contains(.editAccounts)
            case "account.catalog.v1": scopes.contains(.accounts)
            default: true
            }
        }
    }

    var scopeDigest: String { Data(scopes.map(\.rawValue).sorted().joined(separator: "\n").utf8).digest }
}

struct Hello: Codable {
    let deviceId: String
    let publicKey: String
    let publicKeyFingerprint: String
    let lastRevocationVersion: Int
    let capabilities: [String]
    let clientNonce: String
}

struct Challenge: Codable {
    let clientNonce: String
    let nonce: String
    let algorithm: String
}

struct Proof: Codable {
    let nonce: String
    let clientNonce: String
}

struct Accepted: Codable {
    let nonce: String
    let capabilities: [String]
}

struct SyncRequest: Codable {
    let deviceId: String
    let lastSnapshotVersion: Int
    let lastSequence: Int
    let lastConnectionGeneration: Int
    let full: Bool
    var phoneInfo: LinkDevice?
    var accountCards: Bool?
    var mainSwitch: Bool?
}

struct HostStatus: Codable {
    let online: Bool
    let snapshotVersion: Int
}

struct ResyncRequest: Codable {
    let reason: String
    let snapshotVersion: Int
}

struct Revocation: Codable {
    let pairingId: String
    let revocationVersion: Int
    let effectiveAt: Date
    var reason: String?
}

struct RevokeRequest: Codable {
    let pairingId: String
}

struct RelayFailure: Codable {
    let code: String
    var retryable: Bool?
    var reason: String?
    var serverTime: Date?
    var currentGeneration: Int?
    var resyncRequired: Bool?

    var error: ClientError {
        switch code {
        case "expired": .expired
        case "conflict": .conflict
        case "revoked": .revoked
        case "rejected": .rejected
        case "offline": .offline
        case "stale": .stale
        default: .invalidFrame
        }
    }
}

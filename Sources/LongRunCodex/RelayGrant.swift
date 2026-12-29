import CryptoKit
import Foundation
import LongRunCore

/// The Mac remembers only the public identity and scopes it approved. Never
/// infer a grant from the route advertised by a remote peer.
struct RelayGrant: Codable, Equatable {
    let tenantID: String
    let relay: URL
    let hostID: String
    let phoneID: String
    let phoneKey: String
    let route: PairingRoute
    let scopes: [String]
    var phoneAgreementKey: String?
    var device: LinkDevice?
    var lastConnected: Date?
    var revoking: Bool?
    var manages: Bool { phoneAgreementKey != nil && revoking != true }

    func matches(_ config: RelayConfiguration, host: String) -> Bool {
        tenantID == config.tenantID && relay == config.relay && hostID == host
            && route.scopeDigest == Self.digest(scopes) && scopes.contains("session.read")
    }

    static func digest(_ scopes: [String]) -> String {
        Data(SHA256.hash(data: Data(scopes.sorted().joined(separator: "\n").utf8))).base64URL
    }

    static func checkSignature(_ frame: [String: Any], publicKey: String) -> Bool {
        var content = frame
        guard let encoded = content.removeValue(forKey: "signature") as? String,
            let signature = Data(base64URL: encoded), let bytes = Data(base64URL: publicKey),
            let key = try? Curve25519.Signing.PublicKey(rawRepresentation: bytes),
            let input = try? JSONSerialization.data(
                withJSONObject: content, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return false }
        return key.isValidSignature(signature, for: input)
    }

    func authorizes(_ frame: [String: Any], route incoming: PairingRoute) -> Bool {
        guard revoking != true, incoming == route, frame["sourceDeviceId"] as? String == phoneID,
            frame["targetDeviceId"] as? String == hostID, frame["tenantId"] as? String == tenantID,
            let expires = frame["expiresAt"] as? String, let date = ISO8601DateFormatter().date(from: expires),
            date > Date(), date.timeIntervalSinceNow <= 60
        else { return false }
        return Self.checkSignature(frame, publicKey: phoneKey)
    }

    /// No account names or pool membership on a sessions-only pairing.
    func snapshot(_ source: [String: Any], cards: Bool = false, mainSwitch: Bool = false) -> [String: Any] {
        var result = source
        result["deviceId"] = hostID
        if manages {
            if cards && scopes.contains("account.manage") { result["supportsReorder"] = true }
            if let rows = source["accounts"] as? [[String: Any]] {
                let canSwitch = cards && mainSwitch && ["account.manage", "pool.read", "session.control"].allSatisfy(scopes.contains)
                result["accounts"] = rows.map { row in
                    row.filter { key, _ in
                        if ["canSwitchMain", "isMainAccount"].contains(key) { return canSwitch }
                        return cards || !["harness", "subscriptionUntil"].contains(key)
                    }
                }
            }
            if let info = try? JSONEncoder().encode(HostRelayIdentity.computer) {
                result["hostInfo"] = try? PhoneLink.dictionary(info)
            }
        } else {
            // Legacy phones never receive plaintext e-mail, prompts or new schema fields.
            let accounts = source["accounts"] as? [[String: Any]] ?? []
            result["accounts"] = accounts.enumerated().map { index, account in
                var item = account.filter { ["accountRecordId", "planType", "quota", "localAuthorization", "poolId"].contains($0.key) }
                item["displayName"] = "账号 " + String(index + 1)
                return item
            }
            result.removeValue(forKey: "hostInfo")
            result.removeValue(forKey: "catalogVersion")
            result.removeValue(forKey: "catalogComplete")
        }
        if !manages || !scopes.contains("session.control") || !scopes.contains("decision.submit") {
            result["instances"] = (source["instances"] as? [[String: Any]] ?? []).map { raw in
                var instance = raw
                instance["sessions"] = (raw["sessions"] as? [[String: Any]] ?? []).map { row in
                    var session = row
                    if !manages { session.removeValue(forKey: "result") }
                    if !manages || !scopes.contains("session.control") { session["controls"] = [] }
                    if !manages || !scopes.contains("decision.submit") { session.removeValue(forKey: "pendingDecision") }
                    return session
                }
                return instance
            }
        }
        if !scopes.contains("account.catalog") {
            result["accounts"] = []
            result["pools"] = []
        } else if !scopes.contains("pool.read") {
            result["pools"] = []
            let accounts = result["accounts"] as? [[String: Any]] ?? []
            result["accounts"] = accounts.map { $0.filter { $0.key != "poolId" } }
        }
        if result["appliedOperationId"] is NSNull { result.removeValue(forKey: "appliedOperationId") }
        return result
    }
}

extension Data {
    init?(base64URL text: String) {
        let value = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let bytes = Data(base64Encoded: value + String(repeating: "=", count: (4 - value.utf8.count % 4) % 4)),
            bytes.base64URL == text
        else { return nil }
        self = bytes
    }
}

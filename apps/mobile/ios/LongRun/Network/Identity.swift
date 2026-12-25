import UIKit
import CryptoKit
import Foundation
import Security

struct PhoneIdentity: Sendable {
    let id: String
    let signingKey: Curve25519.Signing.PrivateKey
    let agreementKey: Curve25519.KeyAgreement.PrivateKey
    let cacheKey: SymmetricKey

    var publicKey: String { signingKey.publicKey.rawRepresentation.base64URL }
    var agreementPublicKey: String { agreementKey.publicKey.rawRepresentation.base64URL }

    init() {
        id = UUID().uuidString
        signingKey = .init()
        agreementKey = .init()
        cacheKey = .init(size: .bits256)
    }

    private struct Secrets: Codable {
        let id: String
        let signing: Data
        let agreement: Data
        let cache: Data
    }

    private init(_ secrets: Secrets) throws {
        guard secrets.id.isWireID, secrets.cache.count == 32 else { throw ClientError.storage }
        id = secrets.id
        signingKey = try .init(rawRepresentation: secrets.signing)
        agreementKey = try .init(rawRepresentation: secrets.agreement)
        cacheKey = SymmetricKey(data: secrets.cache)
    }

    static func load(service: String = "com.molmind.LongRun.ios.identity.v1") throws -> Self {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: "phone",
            kSecAttrSynchronizable as String: false,
        ]
        var result: CFTypeRef?
        var lookup = query
        lookup[kSecReturnData as String] = true
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            return try Self(JSONDecoder().decode(Secrets.self, from: data))
        }
        guard status == errSecItemNotFound else { throw ClientError.storage }
        let phone = Self()
        let secrets = Secrets(
            id: phone.id, signing: phone.signingKey.rawRepresentation,
            agreement: phone.agreementKey.rawRepresentation,
            cache: phone.cacheKey.withUnsafeBytes { Data($0) })
        var item = query
        item[kSecValueData as String] = try JSONEncoder().encode(secrets)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ClientError.storage }
        return phone
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init(base64URL text: String) throws {
        let value = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - value.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: value + padding), data.base64URL == text
        else { throw ClientError.invalidFrame }
        self = data
    }

    var digest: String { Data(SHA256.hash(data: self)).base64URL }
}

func fingerprint(_ publicKey: String) -> String {
    guard let key = try? Data(base64URL: publicKey), key.count == 32 else { return "—" }
    return SHA256.hash(data: key).prefix(8).enumerated().map {
        ($0.offset > 0 && $0.offset.isMultiple(of: 2) ? " " : "") + String(format: "%02X", $0.element)
    }.joined()
}

/// Durable metadata and read-only projections. Private keys stay in Keychain, never in the cache.
struct LocalVault {
    struct Contents: Codable {
        var records: [Checkpoint] = []
        var retiredPairings: [String: Int] = [:]
    }

    let phone: PhoneIdentity
    let file: URL

    static func open() throws -> Self {
        let phone = try PhoneIdentity.load()
        var directory = URL.applicationSupportDirectory.appending(path: "Guard")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return Self(phone: phone, file: directory.appending(path: "state.v1"))
    }

    func read() throws -> Contents {
        guard FileManager.default.fileExists(atPath: file.path) else { return Contents() }
        let encrypted = try Data(contentsOf: file)
        let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: encrypted), using: phone.cacheKey)
        let value = try JSONDecoder().decode(Contents.self, from: bytes)
        let bindings = value.records.map(\.binding)
        guard bindings.uniqueIDs, Set(bindings.map(\.deviceId)).count == bindings.count,
            Set(bindings.map(\.tenantId)).count <= 1
        else { throw ClientError.storage }
        for entry in value.records {
            let binding = entry.binding
            guard binding.phoneDeviceId == phone.id, Scope.valid(binding.scopes),
                value.retiredPairings[binding.id] == nil, InviteReference.validRelay(binding.relay)
            else { throw ClientError.storage }
            try entry.snapshot?.validate(for: binding, now: .now)
        }
        return value
    }

    func write(_ value: Contents) throws {
        let bytes = try JSONEncoder().encode(value)
        guard let sealed = try AES.GCM.seal(bytes, using: phone.cacheKey).combined else { throw ClientError.storage }
        try sealed.write(to: file, options: [.atomic, .completeFileProtection])
    }
}

extension PhoneIdentity {
    static let aliasKey = "LongRun.phone.alias"

    @MainActor var deviceInfo: LinkDevice {
        let device = UIDevice.current
        let custom = UserDefaults.standard.string(forKey: Self.aliasKey)?.trimmed ?? ""
        let fallback = device.model + " · " + id.prefix(4)
        let name = device.name == device.model || !device.name.isLabel ? fallback : device.name
        var system = utsname()
        uname(&system)
        let hardware = withUnsafeBytes(of: system.machine) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        #if targetEnvironment(simulator)
            let identifier = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? hardware
        #else
            let identifier = hardware
        #endif
        return LinkDevice(name: custom.isLabel ? custom : name,
                          model: Self.modelName(identifier), system: device.systemName + " " + device.systemVersion)
    }

    static func modelName(_ identifier: String) -> String {
        let models = [
            "iPhone11,2": "XS", "iPhone11,4": "XS Max", "iPhone11,6": "XS Max", "iPhone11,8": "XR",
            "iPhone12,1": "11", "iPhone12,3": "11 Pro", "iPhone12,5": "11 Pro Max", "iPhone12,8": "SE (第 2 代)",
            "iPhone13,1": "12 mini", "iPhone13,2": "12", "iPhone13,3": "12 Pro", "iPhone13,4": "12 Pro Max",
            "iPhone14,2": "13 Pro", "iPhone14,3": "13 Pro Max", "iPhone14,4": "13 mini", "iPhone14,5": "13",
            "iPhone14,6": "SE (第 3 代)", "iPhone14,7": "14", "iPhone14,8": "14 Plus",
            "iPhone15,2": "14 Pro", "iPhone15,3": "14 Pro Max", "iPhone15,4": "15", "iPhone15,5": "15 Plus",
            "iPhone16,1": "15 Pro", "iPhone16,2": "15 Pro Max", "iPhone17,1": "16 Pro",
            "iPhone17,2": "16 Pro Max", "iPhone17,3": "16", "iPhone17,4": "16 Plus", "iPhone17,5": "16e",
            "iPhone18,1": "17 Pro", "iPhone18,2": "17 Pro Max", "iPhone18,3": "17", "iPhone18,4": "Air",
            "iPhone18,5": "17e",
        ]
        if let name = models[identifier] { return "iPhone " + name }
        return identifier.isLabel ? identifier : "iPhone"
    }
}

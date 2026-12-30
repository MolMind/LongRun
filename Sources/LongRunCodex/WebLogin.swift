import CryptoKit
import Foundation
import LongRunCore
import Security

/// Only the reusable portion can be serialized, and only for the login Keychain.
package struct WebLogin: CustomStringConvertible, CustomDebugStringConvertible {
    struct Saved: Codable {
        let email: String
        let password: String
        let secret: Data?
    }

    let saved: Saved
    let oneTime: String?
    package var email: String { saved.email }
    package var password: String { saved.password }
    package var description: String { "<Web Login>" }
    package var debugDescription: String { description }

    package enum Invalid: Error { case email, password, verification, temporary }

    package init(email: String, password: String, verification: String, allowTemporary: Bool) throws {
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard email.utf8.count <= 254, parts.count == 2, parts.allSatisfy({ !$0.isEmpty }),
              email.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        else { throw Invalid.email }
        guard !password.isEmpty, password.utf8.count <= 4096, !password.contains("\0") else { throw Invalid.password }
        let input = verification.trimmingCharacters(in: .whitespacesAndNewlines)
        let temporary = input.utf8.count == 6 && input.utf8.allSatisfy { (48...57).contains($0) }
        if temporary && !allowTemporary { throw Invalid.temporary }
        oneTime = temporary ? input : nil
        let secret = input.isEmpty || temporary ? nil : try Self.decodeSecret(input)
        saved = Saved(email: email, password: password, secret: secret)
    }

    init(saved: Saved) {
        self.saved = saved
        oneTime = nil
    }

    /// Pick the account before opening OAuth. A shared email alone cannot
    /// choose between workspaces. The OAuth receipt must still match both IDs.
    package enum MatchError: Error { case ambiguous, changed }

    package func target(in accounts: [Profile], selected: UUID? = nil) throws -> Profile? {
        let digest = PrivateFiles.fingerprint(email.lowercased())
        let matches = accounts.filter { profile in
            guard profile.source != .apiKey, selected == nil || profile.id == selected else { return false }
            if let known = profile.emailDigest { return known == digest }
            return profile.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == email.lowercased()
        }
        if matches.count > 1 { throw MatchError.ambiguous }
        if selected != nil && matches.isEmpty { throw MatchError.changed }
        return matches.first
    }

    package func matches(_ profile: Profile) -> Bool {
        profile.source == nil && profile.emailDigest == PrivateFiles.fingerprint(email.lowercased())
    }

    // RFC 4648 Base32, grouped or padded. Accept only the TOTP parameters we implement.
    private static func decodeSecret(_ input: String) throws -> Data {
        guard input.utf8.count <= 2048, input.utf8.allSatisfy({ $0 < 128 }) else { throw Invalid.verification }
        var key = input
        if input.lowercased().hasPrefix("otpauth:") {
            guard let uri = URLComponents(string: input), uri.host == "totp", let items = uri.queryItems,
                  items.filter({ $0.name == "secret" }).count == 1,
                  let secret = items.first(where: { $0.name == "secret" })?.value,
                  items.allSatisfy({ item in
                      switch item.name {
                      case "algorithm": item.value?.uppercased() == "SHA1"
                      case "digits": item.value == "6"
                      case "period": item.value == "30"
                      default: true
                      }
                  }) else { throw Invalid.verification }
            key = secret
        }
        let raw = key.uppercased().filter { $0 != " " && $0 != "-" }
        let letters = raw.prefix { $0 != "=" }
        let padding = raw.dropFirst(letters.count)
        guard padding.isEmpty || (padding.count < 8 && raw.count.isMultiple(of: 8) && padding.allSatisfy({ $0 == "=" }))
        else { throw Invalid.verification }
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
        var data = Data()
        var bits = 0, buffer = 0
        for c in letters.utf8 {
            guard let n = alphabet.firstIndex(of: c) else { throw Invalid.verification }
            buffer = buffer << 5 | n
            bits += 5
            if bits >= 8 {
                bits -= 8
                data.append(UInt8(buffer >> bits))
                buffer &= (1 << bits) - 1
            }
        }
        guard bits < 5, buffer == 0, (10...128).contains(data.count) else { throw Invalid.verification }
        return data
    }

    package func code(at now: Date) -> String? {
        guard let secret = saved.secret else { return oneTime }
        let counter = UInt64(now.timeIntervalSince1970 / 30).bigEndian
        let message = withUnsafeBytes(of: counter) { Data($0) }
        let digest = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: secret)))
        let offset = Int(digest[19] & 15)
        let value = digest[offset..<offset + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } & 0x7fff_ffff
        return String(format: "%06u", value % 1_000_000)
    }
}

package enum WebLoginStore {
    static func query(_ profile: Profile) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.molmind.LongRun.web-login",
         kSecAttrAccount as String: PrivateFiles.fingerprint(profile.id.uuidString, profile.owner, profile.account),
         kSecAttrSynchronizable as String: false]
    }

    package static func contains(_ profile: Profile) throws -> Bool {
        guard profile.source == nil else { return false }
        let status = SecItemCopyMatching(query(profile) as CFDictionary, nil)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw CodexIssue.keychain }
        return true
    }

    package static func read(_ profile: Profile) throws -> WebLogin? {
        guard profile.source == nil else { throw CodexIssue.identity }
        var request = query(profile)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = result as? Data,
              let saved = try? JSONDecoder().decode(WebLogin.Saved.self, from: bytes) else { throw CodexIssue.keychain }
        let login = WebLogin(saved: saved)
        guard login.matches(profile) else { throw CodexIssue.identity }
        return login
    }

    package static func save(_ login: WebLogin, for profile: Profile) throws {
        guard login.matches(profile) else { throw CodexIssue.identity }
        var item = query(profile)
        let bytes = try JSONEncoder().encode(login.saved)
        item[kSecValueData as String] = bytes
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query(profile) as CFDictionary, [kSecValueData: bytes] as CFDictionary)
        }
        guard status == errSecSuccess else { throw CodexIssue.keychain }
    }

    package static func delete(_ profile: Profile) throws {
        guard profile.source == nil else { return }
        let status = SecItemDelete(query(profile) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CodexIssue.keychain }
    }
}

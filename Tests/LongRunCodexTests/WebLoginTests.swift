import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

struct WebLoginTests {
    private let address = "me@example.com"
    private let vector = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"

    private func login(_ verification: String, temporary: Bool = true) throws -> WebLogin {
        try WebLogin(email: "  Me@example.com ", password: " test only ", verification: verification, allowTemporary: temporary)
    }

    @Test func timeCodesMatchRFC6238() throws {
        for input in [vector, vector.lowercased(), "otpauth://totp/test?secret=\(vector)&algorithm=SHA1&digits=6&period=30"] {
            let value = try login(input)
            #expect(value.code(at: Date(timeIntervalSince1970: 59)) == "287082")
            #expect(value.code(at: Date(timeIntervalSince1970: 1111111109)) == "081804")
            #expect(value.code(at: Date(timeIntervalSince1970: 1111111111)) == "050471")
            #expect(value.code(at: Date(timeIntervalSince1970: 20000000000)) == "353130")
        }
    }

    @Test func onceOnlyAndRedaction() throws {
        let entry = try login("012345")
        #expect(entry.code(at: Date()) == "012345")
        let encoded = try JSONEncoder().encode(entry.saved)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("012345"))
        let restored = WebLogin(saved: try JSONDecoder().decode(WebLogin.Saved.self, from: encoded))
        #expect(restored.code(at: Date()) == nil)
        #expect(restored.password == " test only ")
        #expect(String(describing: entry) == "<Web Login>")
        #expect(String(reflecting: entry) == "<Web Login>")
        #expect(try login("").code(at: Date()) == nil)
        #expect(throws: WebLogin.Invalid.temporary) { try login("012345", temporary: false) }
    }

    @Test func invalidEntries() throws {
        for bad in ["not-an-email", "@", "a@b@c", "a b@example.com"] {
            #expect(throws: WebLogin.Invalid.email) {
                try WebLogin(email: bad, password: "x", verification: "", allowTemporary: false)
            }
        }
        for bad in ["12345", "00000000", "1111111111111111", vector + "=", vector + "A",
                    "otpauth://hotp/test?secret=\(vector)", "otpauth://totp/test?secret=\(vector)&period=60",
                    "otpauth://totp/test?secret=\(vector)&secret=\(vector)", "otpauth://totp/test?secret=\(vector)&digits=8"] {
            #expect(throws: WebLogin.Invalid.verification) { try login(bad) }
        }
    }

    @Test func scopedToVerifiedProfile() throws {
        let entry = try login(vector)
        var profile = Profile(owner: "one", account: "space", name: "primary")
        #expect(!entry.matches(profile))
        profile.emailDigest = PrivateFiles.fingerprint(address)
        #expect(entry.matches(profile))
        for source in [Profile.Source.cockpit, .apiKey, .linkedCodex] {
            profile.source = source
            #expect(!entry.matches(profile))
        }
        profile.source = nil
        profile.emailDigest = PrivateFiles.fingerprint("other@example.com")
        #expect(!entry.matches(profile))
        let key = WebLoginStore.query(profile) as NSDictionary
        for other in [Profile(id: profile.id, owner: "two", account: "space", name: "primary"),
                      Profile(id: profile.id, owner: "one", account: "other", name: "primary"),
                      Profile(owner: "one", account: "space", name: "primary")] {
            #expect(key != WebLoginStore.query(other) as NSDictionary)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_WEB_KEYCHAIN"] == "1"))
    func disposableKeychainEntry() throws {
        var profile = Profile(owner: UUID().uuidString, account: UUID().uuidString, name: "temporary")
        profile.emailDigest = PrivateFiles.fingerprint(address)
        try #require(try !WebLoginStore.contains(profile))
        defer { try? WebLoginStore.delete(profile) }
        try WebLoginStore.save(login("012345"), for: profile)
        #expect(try WebLoginStore.contains(profile))
        let saved = try #require(try WebLoginStore.read(profile))
        #expect(saved.password == " test only ")
        #expect(saved.code(at: Date()) == nil)
        try WebLoginStore.save(login(vector), for: profile)
        #expect(try WebLoginStore.read(profile)?.code(at: Date(timeIntervalSince1970: 59)) == "287082")
        try WebLoginStore.delete(profile)
        #expect(try WebLoginStore.read(profile) == nil)
    }
}

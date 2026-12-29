import CryptoKit
import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

@MainActor struct ServerPairingTests {
    private let now = Date()
    private let identity = HostRelayIdentity()

    private func fixtureConfig() throws -> RelayConfiguration {
        try RelayConfiguration(relay: URL(string: "wss://relay.example.invalid/v1/ws")!,
            api: URL(string: "https://relay.example.invalid")!, tenantID: "test", bootstrapToken: "fixture")
    }

    @Test func rejectCredentialsInServiceURLs() {
        var env = ["LONGRUN_RELAY_URL": "wss://relay.example.invalid/v1/ws",
            "LONGRUN_RELAY_TENANT": "test", "LONGRUN_RELAY_TOKEN": "fixture"]
        #expect(RelayConfiguration.fromEnvironment(env)?.api.absoluteString == "https://relay.example.invalid")
        for url in ["https://relay.example.invalid/?key=invalid", "https://user@relay.example.invalid",
                    "https://relay.example.invalid/#invalid", "http://relay.example.invalid"] {
            env["LONGRUN_RELAY_API_URL"] = url
            #expect(RelayConfiguration.fromEnvironment(env) == nil)
        }
    }

    private func grant(_ scopes: [String], phone: HostRelayIdentity = .init()) throws -> RelayGrant {
        let config = try fixtureConfig()
        return RelayGrant(
            tenantID: config.tenantID, relay: config.relay, hostID: identity.deviceId, phoneID: phone.deviceId,
            phoneKey: phone.publicKey,
            route: PairingRoute(id: "pair", version: 1, revocationVersion: 0, scopeDigest: RelayGrant.digest(scopes)),
            scopes: scopes)
    }

    @Test func guardedSessionsAndCatalogAreScoped() throws {
        var book = Book()
        let pool = try book.create(name: "仅获准时展示")
        var account = Profile(owner: "owner-private", account: "id-private", name: "test@example.com", poolID: pool.id)
        let quota = QuotaWindow(id: "weekly", minutes: 10080, remaining: 73, reset: now.addingTimeInterval(3600))
        account.history.append(.init(account: account.account, checked: now, windows: [quota], allowed: true))
        var api = Profile(owner: "owner", account: "api", name: "sk-fixture-must-not-leak")
        api.source = .apiKey
        book.accounts = [account, api]
        let target = Target(
            environment: .daily, host: "host", account: account.account, workspace: "local-path",
            thread: "private-thread")
        let other = Target(
            environment: .isolated(UUID()), host: "other", account: "other", workspace: "private-path",
            thread: "private-thread")
        var watch = WatchState()
        try watch.bind(target, to: pool.id, at: now)
        var unrelated = GuardRecord(target: other, granted: now)
        unrelated.poolID = pool.id
        watch.records[other.id] = unrelated
        let cache = RelayProjectionCache()
        let source = cache.snapshot(
            hostID: identity.deviceId, book: book, watch: watch,
            titles: [target.id: "中文\n标题", other.id: "unrelated-secret"], now: now)
        let sessionsOnly = try grant(["session.read"]).snapshot(source)
        let sessionData = try JSONSerialization.data(withJSONObject: sessionsOnly)
        let text = String(decoding: sessionData, as: UTF8.self)
        #expect(text.contains("中文 标题"))
        #expect(!text.contains("unrelated-secret"))
        #expect(!text.contains(pool.name))
        #expect(!text.contains("private"))
        #expect((sessionsOnly["accounts"] as? [Any])?.isEmpty == true)
        #expect((sessionsOnly["pools"] as? [Any])?.isEmpty == true)
        let catalog = try grant(["session.read", "account.catalog"]).snapshot(source)
        let accounts = try #require(catalog["accounts"] as? [[String: Any]])
        #expect(accounts.count == 2)
        #expect(accounts[0]["quota"] as? Int == 73)
        #expect(accounts[0]["poolId"] == nil)
        #expect((catalog["pools"] as? [Any])?.isEmpty == true)
        let full = try grant(["session.read", "account.catalog", "pool.read"]).snapshot(source)
        let json = String(decoding: try JSONSerialization.data(withJSONObject: full), as: UTF8.self)
        #expect(json.contains(pool.name))
        #expect(json.contains(pool.id.uuidString))
        #expect(!json.contains("@example.com"))
        #expect(!json.contains("sk-fixture"))
        #expect(!json.contains("private"))
        let later = cache.snapshot(
            hostID: identity.deviceId, book: book, watch: WatchState(), titles: [:],
            now: now.addingTimeInterval(600))
        #expect((later["instances"] as? [Any])?.isEmpty == true)
        #expect((later["accounts"] as? [[String: Any]])?.first?["quota"] == nil)
    }

    @Test func phonePoolReceivesConfirmedBalancesWithoutLosingWindowDetails() throws {
        var book = Book()
        let pool = try book.create(name: "额度测试")
        func account(_ id: String, remaining: Double, allowed: Bool?) -> Profile {
            var profile = Profile(owner: id, account: id, name: id, poolID: pool.id)
            let window = QuotaWindow(id: "week", minutes: 10080, remaining: remaining, reset: now + 600)
            profile.history.append(.init(account: id, checked: now, windows: [window], allowed: allowed))
            return profile
        }
        book.accounts = [account("unknown", remaining: 87, allowed: nil),
                         account("blocked", remaining: 45, allowed: false),
                         account("empty", remaining: 0, allowed: false),
                         account("ok", remaining: 64, allowed: true)]
        let payload = RelayProjectionCache().snapshot(
            hostID: identity.deviceId, book: book, watch: WatchState(), titles: [:], now: now)
        let accounts = try #require(payload["accounts"] as? [[String: Any]])
        #expect(accounts.map { $0["quota"] as? Int } == [nil, nil, 0, 64])
        #expect(accounts.compactMap { $0["weekly"] as? Int } == [87, 45, 0, 64])
    }

    @Test func scopeAndPhoneIdentityMustMatchApproval() throws {
        let phone = HostRelayIdentity()
        let approved = try grant(["session.read"], phone: phone)
        let altered = try grant(["session.read", "account.catalog"], phone: phone)
        var frame: [String: Any] = [
            "type": "sync.request", "tenantId": approved.tenantID,
            "sourceDeviceId": phone.deviceId, "targetDeviceId": identity.deviceId,
            "expiresAt": ISO8601DateFormatter().string(from: now.addingTimeInterval(25)),
            "scopeDigest": approved.route.scopeDigest,
        ]
        let unsigned = try JSONSerialization.data(
            withJSONObject: frame, options: [.sortedKeys, .withoutEscapingSlashes])
        frame["signature"] = try phone.signingKey.signature(for: unsigned).base64URL
        #expect(approved.authorizes(frame, route: approved.route))
        #expect(!approved.authorizes(frame, route: altered.route))
        frame["signature"] = try identity.signingKey.signature(for: unsigned).base64URL
        #expect(!approved.authorizes(frame, route: approved.route))
    }

    @Test func storedGrantsAreBoundToTheMacAndRelay() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).appending(
            path: "grants.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let config = try fixtureConfig()
        let binding = try grant(["session.read"])
        try PrivateFiles.store([binding.route.id: binding], at: file)
        let service = MacPairingService(configuration: config, identity: identity)
        defer { service.stop() }
        try service.restoreGrants(from: file)
        #expect(service.hasGrants)
        let other = MacPairingService(configuration: config, identity: HostRelayIdentity())
        defer { other.stop() }
        try other.restoreGrants(from: file)
        #expect(!other.hasGrants)
        let different = try RelayConfiguration(
            relay: URL(string: "wss://example.invalid/v1/ws")!, api: URL(string: "https://example.invalid")!,
            tenantID: config.tenantID, bootstrapToken: "fixture")
        #expect(!binding.matches(different, host: identity.deviceId))
    }
}

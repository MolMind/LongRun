import Foundation
import CryptoKit
import Security
import LongRunCore

struct Identity: Equatable {
    let plan: String?
    let subscriptionUntil: Date?
    let email: String?
    let emailDigest: String?
    let owner: String
    let workspace: String?
    let mayHaveSharedUsage: Bool

    init(_ raw: JSON) throws {
        guard let account = raw["account"] as? JSON, account["type"] as? String == "chatgpt" else {
            throw CodexIssue.login
        }
        guard let user = raw["userId"] as? String, !user.isEmpty else { throw CodexIssue.identity }
        plan = Subscription.title(account["planType"] as? String)
        subscriptionUntil = Self.subscriptionDate(account)
        email = account["email"] as? String
        emailDigest = email.map { PrivateFiles.fingerprint($0.lowercased()) }
        owner = PrivateFiles.fingerprint(user)
        workspace = (raw["workspaceRouting"] as? JSON)?["chatgptAccountId"] as? String
        let personalPlans = ["free", "go", "plus", "pro", "prolite", "promax"]
        mayHaveSharedUsage = !personalPlans.contains(account["planType"] as? String ?? "")
    }

    private static func subscriptionDate(_ account: JSON) -> Date? {
        let raw = account["subscriptionActiveUntil"] as? String
            ?? account["subscription_active_until"] as? String
            ?? (account["subscription"] as? JSON)?["activeUntil"] as? String
        guard let raw else { return nil }
        return (try? Date(raw, strategy: .iso8601))
            ?? (try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}

struct Limits: Decodable {
    struct Window: Decodable, Equatable {
        let usedPercent: Double
        let windowDurationMins: Int?
        let resetsAt: TimeInterval?
    }
    struct Spending: Decodable, Equatable {
        let limit: String
        let remainingPercent: Double
        let resetsAt: TimeInterval
    }
    struct Bucket: Decodable {
        let limitId: String?
        let limitName: String?
        let individualLimit: Spending?
        let primary: Window?
        let secondary: Window?
        let spendControlReached: Bool?
        let rateLimitReachedType: String?
    }
    struct ResetCredits: Decodable {
        let count: Int?
        private enum CodingKeys: String, CodingKey { case availableCount }

        init(from decoder: Decoder) throws {
            let fields = try? decoder.container(keyedBy: CodingKeys.self)
            let value = try? fields?.decode(Int.self, forKey: .availableCount)
            count = value.flatMap { $0 >= 0 ? $0 : nil }
        }
    }
    let rateLimitResetCredits: ResetCredits?
    let ordinaryUsageAllowed: Bool?
    let accountId: String?
    let rateLimits: Bucket
    let rateLimitsByLimitId: [String: Bucket]?

    func read(for identity: Identity, at date: Date) throws -> Reading {
        guard let id = accountId, !id.isEmpty, identity.workspace == nil || identity.workspace == id else {
            throw CodexIssue.identity
        }
        var buckets = rateLimitsByLimitId ?? [:]
        let main = rateLimits.limitId ?? "codex"
        // A discrepancy with the compatibility view must not unlock a window.
        if let existing = buckets[main] {
            guard existing.primary == rateLimits.primary, existing.secondary == rateLimits.secondary,
                existing.individualLimit == rateLimits.individualLimit,
                existing.spendControlReached == rateLimits.spendControlReached,
                existing.rateLimitReachedType == rateLimits.rateLimitReachedType
            else { throw CodexIssue.quota }
        }
        buckets[main] = rateLimits
        var windows: [QuotaWindow] = []
        var blocked = false
        var shared = identity.mayHaveSharedUsage
        var incomplete = false
        for key in buckets.keys.sorted() {
            guard let bucket = buckets[key] else { continue }
            guard !key.isEmpty, bucket.limitId == nil || bucket.limitId == key else { throw CodexIssue.quota }
            let before = windows.count
            if bucket.spendControlReached == true || bucket.rateLimitReachedType != nil { blocked = true }
            if bucket.rateLimitReachedType?.hasPrefix("workspace_") == true { shared = true }
            let label: String? = {
                guard buckets.count > 1 else { return nil }
                if let name = bucket.limitName, name.count <= 36, !name.isEmpty, !name.contains(where: \.isNewline) {
                    return name
                }
                return key == main ? "通用" : "专用额度"
            }()
            if let spending = bucket.individualLimit, spending.limit != "unlimited" {
                guard (0...100).contains(spending.remainingPercent), spending.resetsAt > 0,
                    let limit = Double(spending.limit), limit.isFinite, limit >= 0
                else { throw CodexIssue.quota }
                windows.append(
                    .init(
                        id: PrivateFiles.fingerprint(key, "spend"), minutes: nil,
                        remaining: spending.remainingPercent, reset: Date(timeIntervalSince1970: spending.resetsAt),
                        category: [label, "个人用量上限"].compactMap { $0 }.joined(separator: " · ")))
            }
            for (index, entry) in [bucket.primary, bucket.secondary].enumerated() {
                guard let entry else { continue }
                guard (0...100).contains(entry.usedPercent), (entry.windowDurationMins ?? 1) > 0 else {
                    throw CodexIssue.quota
                }
                windows.append(
                    QuotaWindow(
                        id: PrivateFiles.fingerprint(key, String(index)), minutes: entry.windowDurationMins,
                        remaining: 100 - entry.usedPercent,
                        reset: entry.resetsAt.map(Date.init(timeIntervalSince1970:)), category: label))
            }
            if windows.count == before { incomplete = true }
        }
        guard !windows.isEmpty else { throw CodexIssue.quota }
        return Reading(
            account: PrivateFiles.fingerprint(id), checked: date, windows: windows,
            allowed: blocked ? false : incomplete ? nil : ordinaryUsageAllowed, shared: shared,
            resetCredits: rateLimitResetCredits?.count, plan: identity.plan,
            subscriptionUntil: identity.subscriptionUntil)
    }
}

extension CodexChannel {
    func identity() async throws -> Identity {
        try await Identity(request("account/read", ["refreshToken": false]))
    }

    func readLimits(for identity: Identity, thread: String? = nil) async throws -> Reading {
        // Background reads include availableCount even when credit details are omitted.
        var args: JSON = ["excludeResetCreditDetails": true, "supportsLunaReserve": false]
        if let thread { args["threadId"] = thread }
        let raw = try await request("account/rateLimits/read", args)
        let limits = try JSONDecoder().decode(Limits.self, from: JSONSerialization.data(withJSONObject: raw))
        let result = try limits.read(for: identity, at: Date())
        guard try await self.identity() == identity else { throw CodexIssue.identity }
        return result
    }

}

extension CodexConnection {
    package func check(_ account: Profile, requireModel: Bool = false) async throws -> Reading {
        try await checkedReading(account, requireModel: requireModel).reading
    }

    func checkedReading(_ account: Profile, requireModel: Bool) async throws -> (reading: Reading, email: String?) {
        guard account.source == nil, profile.id == account.id else { throw CodexIssue.ownership }
        return try await verifiedReading(account, requireModel: requireModel)
    }
}

extension CodexChannel {
    func refreshReading(_ account: Profile, requireModel: Bool) async throws -> (reading: Reading, email: String?) {
        do { return try await verifiedReading(account, requireModel: requireModel) }
        catch CodexIssue.login {
            guard account.source == nil, !readOnly else { throw CodexIssue.login }
            // Only the active Codex backend may rotate tokens. Retry once and
            // recheck both user and workspace before publishing any reading.
            let renewed = try await Identity(request("account/read", ["refreshToken": true]))
            guard renewed.owner == account.owner,
                  renewed.workspace.map({ PrivateFiles.fingerprint($0) == account.account }) ?? true
            else { throw CodexIssue.identity }
            return try await verifiedReading(account, requireModel: requireModel)
        }
    }

    func verifiedReading(_ account: Profile, requireModel: Bool) async throws -> (reading: Reading, email: String?) {
        let user = try await identity()
        guard user.owner == account.owner else { throw CodexIssue.identity }
        let reading = try await readLimits(for: user)
        guard reading.account == account.account else { throw CodexIssue.identity }
        if requireModel { try await checkConfiguredModel() }
        return (reading, user.email)
    }

    func checkConfiguredModel() async throws {
        let config = try await request("config/read", ["includeLayers": false])
        try await checkModel((config["config"] as? JSON)?["model"] as? String)
    }

    func checkModel(_ selected: String?) async throws {
        let response = try await request("model/list", ["includeHidden": false])
        guard let data = response["data"] as? [JSON],
            data.contains(where: { model in
                if let selected { return model["model"] as? String == selected }
                return model["isDefault"] as? Bool == true
            })
        else { throw CodexIssue.model }
    }

}

extension CodexConnection {
    func login(existing: Profile?, name: String, open: (URL) -> Bool) async throws -> Profile {
        guard endpoint.desktop == nil, !profile.test else { throw CodexIssue.ownership }
        if try await isSignedOut() { try await signIn(open: open) }
        let user = try await identity()
        if let existing, user.owner != existing.owner { throw CodexIssue.identity }
        let reading = try await readLimits(for: user)
        var result = existing ?? Profile(id: profile.id, owner: user.owner, account: reading.account, name: name)
        guard result.account == reading.account else { throw CodexIssue.identity }
        result.emailDigest = user.emailDigest
        result.updateContact(user.email)
        result.history.append(reading)
        result.needsLogin = false
        result.readFailed = false
        return result
    }

    func remove(_ account: Profile?, apiKey: Bool) async throws {
        guard endpoint.desktop == nil, !profile.test else { throw CodexIssue.ownership }
        if try await isSignedOut() { return }
        guard account == nil || account?.id == profile.id else { throw CodexIssue.ownership }
        if apiKey {
            guard try await hasAPIKey() else { throw CodexIssue.identity }
        } else if let account {
            guard account.source == nil else { throw CodexIssue.ownership }
            let user = try await identity()
            guard user.owner == account.owner else { throw CodexIssue.identity }
        }
        _ = try await request("account/logout")
        guard try await isSignedOut() else { throw CodexIssue.login }
    }
}

/// A single official backend owns credential refresh. An active window lends its
/// existing connection. Otherwise a short-lived backend is leased exclusively.
@MainActor package final class Accounts {
    var active: Set<UUID> = []
    package internal(set) var switchingInstance = false
    private var adding = false
    var readingLinked = false
    package init() {}

    func install() async throws -> Installation {
        let result = try await Installation.checked()
        try await CodexCapabilities.require(.account, installation: result)
        return result
    }

    package func prepareLogin() async throws {
        _ = try await install()
        try Task.checkCancellation()
    }

    func use<T>(
        _ id: UUID, exclusive: Bool = false, apiKey: Bool = false, guardIndex: UUID? = nil,
        body: (CodexConnection) async throws -> T
    ) async throws -> T {
        guard !switchingInstance || (!exclusive && Desktop.running(id)?.isNative == false), active.insert(id).inserted else { throw StorageError.busy }
        defer { active.remove(id) }
        let profile = try ProfileHome(id: id, createIfMissing: exclusive)
        let backend: Backend?
        let endpoint: Endpoint
        if exclusive, Desktop.running(id) != nil { throw StorageError.busy }
        if let current = try Endpoint.current(profile) {
            guard !apiKey, !exclusive, current.desktop != nil else { throw StorageError.busy }
            backend = nil
            endpoint = current
        } else {
            let server = try await Backend(profile, installation: install(), standby: true, apiKey: apiKey, guardIndex: guardIndex)
            backend = server
            endpoint = server.endpoint
        }
        do {
            try await backend?.ready()
            let session: CodexConnection
            if let backend {
                session = try CodexConnection(standby: backend)
            } else {
                session = try CodexConnection(profile, endpoint: endpoint)
            }
            try await session.connect()
            let value: T
            do { value = try await body(session) } catch { session.close(); throw error }
            session.close()
            await backend?.stop()
            return value
        } catch {
            await backend?.stop()
            throw error
        }
    }

    package func login(id: UUID, existing: Profile?, name: String, open: (URL) -> Bool) async throws -> Profile {
        guard !adding, !switchingInstance else { throw StorageError.busy }
        adding = true
        defer { adding = false }
        let association = try LoginBinding.load().first { $0.id == id }
        if let association {
            guard let existing, existing.owner == association.owner, existing.account == association.account else {
                throw CodexIssue.ownership
            }
            if let runtime = try association.runtime() {
                guard try Desktop.idle(runtime) else { throw CodexIssue.instanceBusy }
            } else {
                guard try Desktop.mainIdle() else { throw CodexIssue.instanceBusy }
            }
        }
        let result = try await use(id, exclusive: true) { try await $0.login(existing: existing, name: name, open: open) }
        try association?.detach()
        return result
    }

    package enum ResetOutcome: String, Sendable {
        case reset, nothingToReset, noCredit, alreadyRedeemed, uncertain
    }

    package func consumeReset(_ profile: Profile) async throws -> ResetOutcome {
        guard profile.source == nil, !profile.needsLogin else { throw CodexIssue.ownership }
        func consume(_ session: CodexChannel) async throws -> ResetOutcome {
            let latest = try await session.verifiedReading(profile, requireModel: false).reading
            guard let credits = latest.resetCredits else { throw CodexIssue.quota }
            guard credits > 0 else { return .noCredit }
            try Task.checkCancellation()
            // A lost response may still have spent a credit. Never replay automatically.
            let result = try? await session.request("account/rateLimitResetCredit/consume",
                                                    ["idempotencyKey": UUID().uuidString])
            return (result?["outcome"] as? String).flatMap(ResetOutcome.init) ?? .uncertain
        }
        if let outcome = try await withProjectedLogin(profile, mutating: true, body: consume) { return outcome }
        return try await use(profile.id) { try await consume($0) }
    }

    /// Check visibility without opening a desktop or loading a thread into it.
    package func canRestore(_ profile: Profile, targets: [Target], guardIndex: UUID) async throws -> Bool {
        guard profile.source == nil, !profile.needsLogin, !targets.isEmpty, Desktop.running(profile.id) == nil else {
            return false
        }
        return try await use(profile.id, guardIndex: guardIndex) { session in
            guard session.endpoint.desktop == nil else { return false }
            let user = try await session.identity()
            guard user.owner == profile.owner, let workspace = user.workspace,
                PrivateFiles.fingerprint(workspace) == profile.account else { throw CodexIssue.identity }
            for target in targets {
                let result = try await session.request("thread/read", ["threadId": target.thread, "includeTurns": false])
                guard let row = result["thread"] as? JSON, ThreadDecoder.matches(row, target: target) else { return false }
            }
            return true
        }
    }

    package func continueGuard(_ events: [Observation], profile: Profile, endpoint: Endpoint,
                               validate: @escaping () throws -> Void) async throws {
        try await use(profile.id) { session in
            guard session.endpoint == endpoint else { throw CodexIssue.ownership }
            try await session.resumeGuard(events, to: profile) {
                guard Desktop.running(profile.id) == endpoint else { throw CodexIssue.ownership }
                try validate()
            }
        }
    }

    package func refresh(_ profile: Profile, model: Bool = false) async throws -> (reading: Reading, email: String?) {
        if profile.source == .linkedCodex {
            guard !model else { throw CodexIssue.ownership }
            let linked = try await linkedProfile(name: profile.name, matching: profile)
            guard let current = linked.history.last else { throw CodexIssue.quota }
            return (current, linked.email)
        }
        guard profile.source == nil else { throw CodexIssue.quota }
        if let result = try await withProjectedLogin(profile, mutating: true, body: { channel in
            try await channel.refreshReading(profile, requireModel: model)
        }) { return result }
        return try await use(profile.id) { session in
            guard session.profile.id == profile.id else { throw CodexIssue.ownership }
            return try await session.refreshReading(profile, requireModel: model)
        }
    }

    package enum Removal { case normal, local, unconfirmed }

    // Only an explicit confirmation in the account list may use this fallback.
    package func removeFromCatalog(_ account: Profile) async throws -> Removal {
        if account.source == .linkedCodex || account.source == .cockpit { return .normal }
        let profile = try ProfileHome(id: account.id)
        if let result = try await forgetProjection(account, profile: profile) { return result }
        try checkMainWindow(profile)
        do {
            try await remove(id: account.id, account: account)
            return .normal
        } catch let issue as CodexIssue where Self.canForget(issue) {
            try Task.checkCancellation()
            try checkMainWindow(profile)
            guard !active.contains(account.id) else { throw StorageError.busy }
            return try Self.clearPrivateLogin(profile)
        }
    }

    static func clearPrivateLogin(_ profile: ProfileHome) throws -> Removal {
        try clearLocal(profile) { key in
            let query: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: "Codex Auth",
                kSecAttrAccount: key,
            ]
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
    }

    private func checkMainWindow(_ profile: ProfileHome) throws {
        if try Desktop.running(profile.id) != nil || LoginBinding.load().contains(where: { $0.id == profile.id }) {
            throw CodexIssue.instanceBusy
        }
        if let path = Desktop.mainEndpoint()?.codexHome,
           URL(fileURLWithPath: path).resolvingSymlinksInPath().path == profile.home.resolvingSymlinksInPath().path {
            throw StorageError.busy
        }
    }

    static func canForget(_ issue: CodexIssue) -> Bool {
        [.identity, .rejected, .login, .localLogin, .keychain, .timeout, .disconnected, .missing].contains(issue)
    }

    static func clearLocal(_ profile: ProfileHome, deleteKey: (String) -> Bool) throws -> Removal {
        let lease = try FileLease(profile.lock)
        defer { withExtendedLifetime(lease) {} }
        if let previous = try PrivateFiles.read(Endpoint.self, from: profile.endpoint),
           kill(previous.pid, 0) == 0 || previous.desktop.map({ kill($0, 0) == 0 }) == true {
            throw StorageError.busy
        }
        let path = profile.home.resolvingSymlinksInPath().path
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let cleared = deleteKey("cli|" + digest)
        // Never recursively delete a directory or touch the host's session metadata.
        let removed = unlink(profile.home.appending(path: "auth.json").path) == 0 || errno == ENOENT
        return cleared && removed ? .local : .unconfirmed
    }

    package func remove(id: UUID, account: Profile?, pendingKey: Bool = false) async throws {
        if account?.source == .linkedCodex || account?.source == .cockpit { return }
        let key = account?.source == .apiKey || (account == nil && pendingKey)
        try await use(id, exclusive: true, apiKey: key) { try await $0.remove(account, apiKey: key) }
    }
}

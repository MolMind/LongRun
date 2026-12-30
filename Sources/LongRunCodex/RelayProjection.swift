import Foundation
import LongRunCore

/// Bounded state for the authenticated phone route. Only exact, currently actionable
/// prompts are projected. Credentials, terminal output and thread history stay on the Mac.
@MainActor package final class RelayProjectionCache {
    private(set) var snapshotVersion = 0
    private var value: [String: Any] = [:]
    private var sessionCache: [String: [String: Any]] = [:]
    private var catalogIdentity: [String] = []
    package private(set) var catalogVersion = 0
    private var content: NSDictionary?

    package init() {}

    package func update(profile: Profile, endpoint: Endpoint, threads: [LiveThread], reading: Reading?) {
        advance(at: Date())
        let sessions: [[String: Any]] = threads.prefix(500).map { thread in
            let observation = thread.observation
            let session: [String: Any] = [
                "sessionId": observation.target.thread,
                "title": label(thread.title, fallback: "LongRun 会话"),
                "state": state(for: observation.activity),
                "sourceRevision": snapshotVersion,
                "controls": [],
            ]
            return session
        }
        var account: [String: Any] = [
            "accountRecordId": profile.id.uuidString,
            "displayName": accountName(profile),
            "planType": reading?.plan ?? "ChatGPT",
            "localAuthorization": "verified",
        ]
        if let remaining = reading?.limiting?.remaining { account["quota"] = Int(remaining.rounded()) }
        value = [
            "deviceId": endpoint.instance.uuidString,
            "snapshotVersion": snapshotVersion,
            "lastSyncedAt": ISO8601DateFormatter().string(from: Date()),
            "instances": [
                [
                    "codexInstanceId": endpoint.instance.uuidString,
                    "displayName": "LongRun Codex",
                    "sessions": sessions,
                ]
            ],
            "accounts": [account],
            "pools": [],
        ]
    }

    package func payload() -> [String: Any] { value }

    private func advance(at now: Date) {
        snapshotVersion = max(snapshotVersion + 2, Int(now.timeIntervalSince1970 * 1_000))
    }

    private func label(_ raw: String, fallback: String) -> String {
        let parts = raw.components(separatedBy: .controlCharacters.union(.newlines))
        let clean = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        var result = ""
        for scalar in clean.unicodeScalars {
            if result.utf8.count + scalar.utf8.count > 180 { break }
            result.unicodeScalars.append(scalar)
        }
        return result.isEmpty ? fallback : result
    }

    private func accountName(_ profile: Profile) -> String {
        let fallback = (profile.source == .apiKey ? "API 账号 " : "Codex 账号 ") + profile.id.uuidString.prefix(4)
        if profile.source == .apiKey || profile.name.hasPrefix("sk-") || profile.name.contains("@")
            || profile.email?.hasPrefix(profile.name + "@") == true
        {
            return fallback
        }
        return label(profile.name, fallback: fallback)
    }

    private func phoneAccount(_ profile: Profile, now: Date, poolIDs: Set<UUID>) -> [String: Any] {
        let reading = profile.displayedReading(at: now)
        let current = profile.current(at: now)
        let cached = profile.source == .cockpit ? profile.cockpitSnapshot : nil
        let rawPlan = profile.subscription.plan
        let plan = Subscription.title(rawPlan) ?? label(rawPlan ?? "", fallback: "ChatGPT")
        let formatter = ISO8601DateFormatter()
        let email = profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = profile.source != .apiKey && email.contains("@") && !email.hasPrefix("sk-")
            && email.utf8.count <= 512 && email.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil
        var item: [String: Any] = [
            "accountRecordId": profile.id.uuidString, "displayName": address ? email : accountName(profile),
            "planType": profile.source == .apiKey ? "API Key" : plan,
            "localAuthorization": profile.needsLogin || profile.source == .cockpit ? "required" :
                (current != nil || profile.source == .apiKey ? "verified" : "unknown"),
            "canRefresh": profile.canRefreshQuota,
        ]
        item["harness"] = profile.harness?.lowercased().contains("claude") == true ? "claude" : "codex"
        if profile.source != .apiKey, plan != "Free", let until = profile.subscription.until { item["subscriptionUntil"] = formatter.string(from: until) }
        if let id = profile.poolID, poolIDs.contains(id) { item["poolId"] = id.uuidString }
        guard profile.source != .apiKey else { return item }
        if let quota = current?.confirmedRemaining { item["quota"] = Int(quota.rounded()) }
        if let checked = reading?.checked ?? cached?.at { item["quotaCheckedAt"] = formatter.string(from: checked) }
        let windows = reading?.windows ?? []
        let short = windows.filter { $0.minutes == 300 }.min { $0.remaining < $1.remaining }
        let week = windows.filter { $0.minutes == 10080 }.min { $0.remaining < $1.remaining }
        if let value = short.map({ Int($0.remaining.rounded()) }) ?? cached?.short {
            item["fiveHour"] = min(100, max(0, value))
        }
        if let value = week.map({ Int($0.remaining.rounded()) }) ?? cached?.weekly {
            item["weekly"] = min(100, max(0, value))
        }
        if let date = short?.reset { item["fiveHourReset"] = formatter.string(from: date) }
        if let date = week?.reset { item["weeklyReset"] = formatter.string(from: date) }
        // Never suppress a real short window, including for high-tier plans.
        item["weeklyOnly"] = item["fiveHour"] == nil && item["weekly"] != nil
            && ["Pro", "Pro Max", "Team", "Business", "Enterprise", "Edu Pro"].contains(plan)
        return item
    }

    /// Only the local guard journal can authorize including a session.
    package func snapshot(
        hostID: String, book: Book, watch: WatchState, titles: [String: String], now: Date = Date(),
        sessionDetails: [String: [String: Any]] = [:], main: PhoneCatalog.Main? = nil, forceAdvance: Bool = false
    ) -> [String: Any] {
        let next = max(snapshotVersion + 2, Int(now.timeIntervalSince1970 * 1_000))
        var identity = book.pools.map { [$0.id.uuidString, $0.name, $0.environmentID.uuidString, $0.mode.rawValue] }.flatMap { $0 }
            + book.accounts.map { [$0.id.uuidString, $0.owner, $0.account, $0.poolID?.uuidString ?? "", $0.source?.rawValue ?? ""] }.flatMap { $0 }
        if let main {
            identity += [main.binding.authorization.uuidString, main.endpoint.uuidString, main.accountID.uuidString]
            identity += main.candidates.map(\.uuidString).sorted()
        }
        if catalogVersion == 0 || identity != catalogIdentity {
            catalogVersion = next
            catalogIdentity = identity
        }
        var instances: [[String: Any]] = []
        var sessionsByID: [String: [String: Any]] = [:]
        var remaining = 500
        var promptBudget = 156_000
        for pool in book.pools where instances.count < 32 {
            guard pool.mode == .codex, let binding = watch.guards[pool.id],
                binding.environmentID == nil || binding.environmentID == pool.environmentID
            else { continue }
            let rows = watch.records.values.filter {
                $0.poolID == pool.id && $0.target.environment == binding.environment && $0.target.host == binding.host
                    && $0.target.account == binding.account && $0.target.identified
            }.sorted { $0.target.id < $1.target.id }
            let sessions: [[String: Any]] = rows.prefix(remaining).map { record in
                let id = record.target.id
                var session: [String: Any] = [
                    "sessionId": id, "title": label(titles[id] ?? "", fallback: "守护会话"),
                    "state": state(for: record.status), "controls": [],
                ]
                if !binding.isMonitor, let detail = sessionDetails[id], let bytes = try? PhoneLink.json(detail), bytes.count <= promptBudget {
                    promptBudget -= bytes.count
                    for key in ["state", "controls", "pendingDecision", "result"] where detail[key] != nil {
                        session[key] = detail[key]
                    }
                }
                let cacheKey = pool.environmentID.uuidString + "/" + id
                // Preserve editor, keyboard and prompt identity across heartbeats and unrelated updates.
                if var old = sessionCache[cacheKey], let revision = old.removeValue(forKey: "sourceRevision") as? Int,
                    NSDictionary(dictionary: old).isEqual(to: session) {
                    session["sourceRevision"] = revision
                } else { session["sourceRevision"] = next }
                sessionsByID[cacheKey] = session
                return session
            }
            remaining -= sessions.count
            instances.append([
                "codexInstanceId": pool.environmentID.uuidString,
                "displayName": binding.environment == .daily ? "主 Codex" : "Codex " + String(instances.count + 1),
                "sessions": sessions,
            ])
        }
        sessionCache = sessionsByID
        let pools = book.pools.prefix(128)
        let poolIDs = Set(pools.map(\.id))
        let complete = book.accounts.count <= 256 && book.pools.count <= 128
        let accounts = book.accounts.prefix(256).map { profile in
            var item = phoneAccount(profile, now: now, poolIDs: poolIDs)
            if complete, profile.id == main?.accountID { item["isMainAccount"] = true }
            if complete, main?.candidates.contains(profile.id) == true { item["canSwitchMain"] = true }
            return item
        }
        var result: [String: Any] = [
            "deviceId": hostID, "instances": instances, "accounts": accounts,
            "catalogVersion": catalogVersion, "catalogComplete": complete,
            "pools": pools.map { ["poolId": $0.id.uuidString, "name": label($0.name, fallback: "资源池")] },
        ]
        if forceAdvance || content?.isEqual(to: result) != true {
            content = NSDictionary(dictionary: result)
        }
        // Every verified sync receives a fresh transport version. Session sourceRevision
        // remains stable when its visible content is unchanged.
        snapshotVersion = next
        result["snapshotVersion"] = snapshotVersion
        result["lastSyncedAt"] = ISO8601DateFormatter().string(from: now)
        return result
    }

    private func state(for status: GuardStatus) -> String {
        switch status {
        case .approval: "waitingForApproval"
        case .answer: "waitingForDecision"
        case .running, .retrying, .reviewing, .restored: "running"
        case .resting: "idle"
        case .waiting: "quotaPaused"
        case .cancelled: "paused"
        case .completed, .ended: "completed"
        case .observing, .disconnected, .yielding, .verifying, .uncertain, .missingProof, .changed, .unknown,
            .activeUnverified:
            "unknown"
        }
    }

    private func state(for activity: Activity) -> String {
        switch activity {
        case .approval: return "waitingForApproval"
        case .answer: return "waitingForDecision"
        case .running, .retrying, .reviewing, .activeUnverified: return "running"
        case .resting: return "idle"
        case .stopped, .unknown, .offline, .priorAuthorizationFailure, .authorizationFailure: return "failed"
        case .ended, .finished: return "completed"
        case .exhausted: return "quotaPaused"
        }
    }
}

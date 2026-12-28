import Foundation

package enum Notice: String, Codable, Sendable { case approval, answer, login, uncertain, exhausted, completed, manual }

/// One pool-level guard. Session records are children of this binding and may
/// be discovered later as the Codex environment opens more projects.
package struct CodexGuard: Codable, Sendable, Equatable, Identifiable {
    package let poolID: UUID
    /// Stable environment identity owned by the pool. It survives account rotation.
    package let environmentID: UUID?
    package let environment: Target.Environment
    package var host: String
    package var account: String
    package var accountID: UUID?
    package let granted: Date
    package let authorization: UUID
    package var id: UUID { poolID }

    package init(
        poolID: UUID, environmentID: UUID? = nil, environment: Target.Environment, host: String, account: String,
        accountID: UUID? = nil, granted: Date
    ) {
        self.poolID = poolID
        self.environmentID = environmentID
        self.environment = environment
        self.host = host
        self.account = account
        self.accountID = accountID
        self.granted = granted
        authorization = UUID()
    }
}

package struct WatchState: Codable, Sendable, Equatable {
    package var records: [String: GuardRecord] = [:]
    package var guards: [UUID: CodexGuard] = [:]
    package var review: [ReviewDay] = []
    var windowUsage: [String: UsageCursor]?
    var importedWindowHistory: Bool?
    private var notices: Set<String> = []
    // Keep a non-content digest even after revocation. Reauthorizing the very
    // same terminal turn cannot cause an already attempted submission to repeat.
    private var submitted: Set<String> = []
    private var muted: Set<String> = []
    private var exhausted: Set<String> = []

    package init() {}
    func requiresCommit(after old: WatchState) -> Bool {
        guard records.count == old.records.count, guards == old.guards, review == old.review,
            windowUsage == old.windowUsage, importedWindowHistory == old.importedWindowHistory, notices == old.notices,
            muted == old.muted, exhausted == old.exhausted, submitted == old.submitted
        else { return true }
        return records.contains { id, record in
            guard let before = old.records[id] else { return true }
            return !record.equivalentOnDisk(to: before)
        }
    }

    package mutating func grant(_ target: Target, at time: Date, automatic: Bool = false) {
        guard target.identified else { return }
        if automatic {
            guard case .isolated = target.environment, !muted.contains(target.id) else { return }
        }
        muted.remove(target.id)
        if records[target.id] == nil {
            var record = GuardRecord(target: target, granted: time)
            if var cursor = windowUsage?.removeValue(forKey: target.windowUsageID) {
                cursor.checkpoint = time
                record.meter = cursor
            }
            records[target.id] = record
        }
    }
    package mutating func bind(_ target: Target, to pool: UUID, at time: Date) throws {
        try bindCodex(
            pool: pool, environment: target.environment, host: target.host, account: target.account,
            accountID: nil, at: time)
        try attach(target, to: pool, at: time)
    }

    package mutating func bindCodex(
        pool: UUID, environmentID: UUID? = nil, environment: Target.Environment, host: String, account: String,
        accountID: UUID? = nil, at time: Date
    ) throws {
        guard !host.isEmpty, !account.isEmpty, guards[pool] == nil,
              environment != .daily || !guards.values.contains(where: { $0.environment == .daily }) else {
            throw PoolIssue.apiGuardConflict
        }
        guards[pool] = CodexGuard(
            poolID: pool, environmentID: environmentID, environment: environment, host: host, account: account,
            accountID: accountID, granted: time)
    }

    package mutating func switchCodex(
        pool: UUID, accountID: UUID, account: String, host: String
    ) throws {
        guard var binding = guards[pool] else { throw PoolIssue.apiGuardConflict }
        binding.accountID = accountID
        binding.account = account
        binding.host = host
        binding = CodexGuard(
            poolID: binding.poolID, environmentID: binding.environmentID, environment: binding.environment == .daily ? .daily : .isolated(accountID), host: host,
            account: account, accountID: accountID, granted: binding.granted)
        guards[pool] = binding
        for id in records.keys where records[id]?.poolID == pool {
            records[id]?.disconnect()
        }
    }

    // Closed tabs retain their binding across a switch. stopForRotation separately
    // verifies the exact loaded inventory before interrupting any live turn.
    package func rotationTargets(pool: UUID, observed: [Observation]) -> [Target]? {
        let live = Set(observed.map(\.target))
        let members = records.values.filter { $0.poolID == pool }
        let targets = members.map(\.target)
        guard let binding = guards[pool], live.isSubset(of: targets), Set(targets.map(\.thread)).count == targets.count,
              members.allSatisfy({ record in
                  record.target.environment == binding.environment && record.target.account == binding.account &&
                  record.target.host == binding.host && (live.contains(record.target) || record.safeToRotateWhenUnobserved)
              })
        else { return nil }
        return targets
    }

    /// A manual stop is never an instruction to resume. Only the exact live
    /// turns in this snapshot may be interrupted by the handoff.
    package func canRotate(pool: ResourcePool, account: Profile, host: String, observed: [Observation], at now: Date, manualRecovery: Bool = false) -> Bool {
        guard pool.mode == .codex, account.poolID == pool.id, account.source == nil,
            let binding = guards[pool.id], binding.accountID == account.id,
            binding.environmentID == pool.environmentID, (binding.environment == .isolated(account.id) || binding.environment == .daily),
            binding.host == host, binding.account == account.account,
            account.current(at: now)?.lowForGuard == true,
            manualRecovery || observed.contains(where: { $0.requiresHandoff }),
            Set(observed.map { $0.target.thread }).count == observed.count,
            Set(observed.map(\.target)).count == observed.count,
            rotationTargets(pool: pool.id, observed: observed) != nil
        else { return false }
        return observed.allSatisfy { event in
            let target = event.target
            guard target.environment == binding.environment, target.host == binding.host,
                target.account == binding.account, !event.turn.isEmpty,
                event.activity.permitsRestart || event.activity == .running,
                event.input != .editing, event.input != .queued,
                let record = records[target.id], record.poolID == pool.id, record.failure?.intent == nil,
                record.status != .changed, record.status != .disconnected
            else { return false }
            if event.activity == .running { return record.status == .running }
            if case .exhausted = event.activity {
                guard case .waiting = record.status, record.failure?.turn == event.turn else { return false }
            }
            return true
        }
    }

    package mutating func migrateCodexSessions(_ sessions: [String: Target], pool: UUID) throws {
        guard guards[pool] != nil else { throw PoolIssue.apiGuardConflict }
        for oldID in Array(records.keys) {
            guard let old = records[oldID], old.poolID == pool else { continue }
            guard let target = sessions[old.target.thread] else {
                records[oldID]?.invalidate()
                continue
            }
            let replacement = old.migrated(to: target, pool: pool)
            records.removeValue(forKey: oldID)
            records[target.id] = replacement
            muted.remove(oldID)
        }
    }

    package mutating func attach(_ target: Target, to pool: UUID, at time: Date) throws {
        guard target.identified, records[target.id] == nil,
            !muted.contains(target.id),
            let binding = guards[pool], binding.environment == target.environment,
            binding.host == target.host, binding.account == target.account
        else { throw PoolIssue.unknown }
        grant(target, at: time)
        records[target.id]?.poolID = pool
    }

    package mutating func revokeCodex(_ pool: UUID) {
        let ids = records.values.filter { $0.poolID == pool }.map { $0.target.id }
        for id in ids { revoke(records[id]!.target) }
        guards.removeValue(forKey: pool)
    }

    package mutating func revoke(_ target: Target) {
        finishSample(target.id)
        if let cursor = records.removeValue(forKey: target.id)?.meter, case .isolated = target.environment {
            rememberWindowUsage(cursor, for: target.windowUsageID)
        }
        if case .isolated = target.environment { muted.insert(target.id) }
    }
    package mutating func pause(_ id: String, changed: Bool = false) {
        finishSample(id)
        if changed { records[id]?.invalidate() } else { records[id]?.disconnect() }
    }
    mutating func prepare(_ target: Target, latest: Observation, reading: Reading, now: Date) -> Continuation? {
        let key = PrivateFiles.fingerprint(target.id, latest.turn)
        guard !submitted.contains(key) else {
            records[target.id]?.suppressReplay()
            return nil
        }
        guard let result = records[target.id]?.prepare(latest, reading: reading, now: now) else { return nil }
        submitted.insert(key)
        return result
    }
    package mutating func notifyOnce(_ kind: Notice, target: Target, event: String) -> Bool {
        guard !event.isEmpty, records[target.id] != nil else { return false }
        return notices.insert(PrivateFiles.fingerprint(kind.rawValue, target.id, event)).inserted
    }
    package mutating func markExhaustion(scope: String, allExhausted: Bool) -> Bool {
        if !allExhausted { exhausted.remove(scope); return false }
        return exhausted.insert(scope).inserted
    }
}

/// One writer. Never expose an effect to the caller before its intent is on disk.
@MainActor package final class WatchJournal {
    package private(set) var state: WatchState
    private let url: URL?
    private let lease: FileLease?

    package init(url: URL? = nil) throws {
        self.url = url
        if let url {
            lease = try FileLease(url.appendingPathExtension("lock"))
            state = try PrivateFiles.read(WatchState.self, from: url) ?? WatchState()
        } else {
            lease = nil
            state = WatchState()
        }
        // Older journals stored only per-session records. Promote their first
        // record for each pool into the pool-level Codex binding.
        for record in state.records.values {
            guard let pool = record.poolID, state.guards[pool] == nil,
                case .isolated = record.target.environment else { continue }
            state.guards[pool] = CodexGuard(
                poolID: pool, environmentID: nil, environment: record.target.environment, host: record.target.host,
                account: record.target.account, granted: record.granted)
        }
        for id in state.records.keys { state.pause(id) }
    }

    @discardableResult
    package func update<T>(_ apply: (inout WatchState) throws -> T) throws -> T {
        var draft = state
        let result = try apply(&draft)
        draft.recordChanges(from: state, at: Date())
        if let url, draft.requiresCommit(after: state) { try PrivateFiles.store(draft, at: url) }
        state = draft
        return result
    }
}

@MainActor package protocol GuardProvider {
    func current(_ target: Target) async throws -> Observation
    func quota(_ target: Target) async throws -> Reading
    /// Must reject if target, settings, input, revision or user authorization changed.
    /// Providers without this guarantee must never return a revision.
    func startIfUnchanged(_ action: Continuation) async throws
}

@MainActor package final class GuardLoop {
    let journal: WatchJournal
    private var inFlight = Set<String>()
    package init(journal: WatchJournal) { self.journal = journal }

    package func check(_ target: Target, with host: any GuardProvider, now: () -> Date = Date.init) async throws {
        let id = target.id
        guard let initial = journal.state.records[id], inFlight.insert(id).inserted else { return }
        defer { inFlight.remove(id) }
        func current() -> Bool {
            journal.state.records[id]?.authorization == initial.authorization && !Task.isCancelled
        }
        do {
            let sample = try await host.current(target)
            guard current() else { return }
            try journal.update { $0.records[id]?.observe(sample) }
            guard let record = journal.state.records[id], let pending = record.failure,
                pending.intent == nil, case .waiting(let date) = record.status,
                (date ?? .distantPast) <= now()
            else { return }
            let reading = try await host.quota(target)
            guard current() else { return }
            let latest = try await host.current(target)
            guard current() else { return }
            // The quota read belongs to the interruption we inspected. Even if
            // another turn failed before the read returned, it needs its own check.
            guard latest.turn == pending.turn,
                journal.state.records[id]?.failure?.turn == pending.turn
            else {
                try journal.update { $0.records[id]?.observe(latest) }
                return
            }
            let action = try journal.update { $0.prepare(target, latest: latest, reading: reading, now: now()) }
            guard let action, current() else { return }
            try await host.startIfUnchanged(action)
            let receipt = try await host.current(target)
            guard current() else { return }
            try journal.update { $0.records[id]?.observe(receipt) }
        } catch {
            if current() { try journal.update { $0.pause(id) } }
            throw error
        }
    }
}

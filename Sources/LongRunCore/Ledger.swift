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
    // Older guards already had control permission. A native observation can
    // only be upgraded by a new, explicit authorization on this Mac.
    private var monitorOnly: Bool?
    // A user can stop a single conversation for the lifetime of the guard.
    // Rotation changes the account and host, but not the project or thread.
    fileprivate var excluded: Set<String>?
    fileprivate func exclusion(_ target: Target) -> String {
        PrivateFiles.fingerprint("excluded", target.workspace, target.thread)
    }
    private var phoneSwitch: Bool?
    package var permitsPhoneSwitch: Bool { !isMonitor && environment == .daily && phoneSwitch == true }
    fileprivate mutating func permitPhoneSwitch(_ enabled: Bool) { phoneSwitch = enabled ? true : nil }

    package var isMonitor: Bool { monitorOnly == true }
    package var id: UUID { poolID }

    package init(
        poolID: UUID, environmentID: UUID? = nil, environment: Target.Environment, host: String, account: String,
        accountID: UUID? = nil, granted: Date, monitorOnly: Bool = false
    ) {
        self.poolID = poolID
        self.environmentID = environmentID
        self.environment = environment
        self.host = host
        self.account = account
        self.accountID = accountID
        self.granted = granted
        self.monitorOnly = monitorOnly ? true : nil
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
        accountID: UUID? = nil, at time: Date, monitorOnly: Bool = false
    ) throws {
        guard !host.isEmpty, !account.isEmpty, guards[pool] == nil,
              environment != .daily || !guards.values.contains(where: { $0.environment == .daily }) else {
            throw PoolIssue.apiGuardConflict
        }
        guards[pool] = CodexGuard(
            poolID: pool, environmentID: environmentID, environment: environment, host: host, account: account,
            accountID: accountID, granted: time, monitorOnly: monitorOnly)
    }

    package mutating func switchCodex(
        pool: UUID, accountID: UUID, account: String, host: String, enableControl: Bool = false
    ) throws {
        guard let binding = guards[pool] else { throw PoolIssue.apiGuardConflict }
        var updated = CodexGuard(
            poolID: binding.poolID, environmentID: binding.environmentID, environment: binding.environment == .daily ? .daily : .isolated(accountID), host: host,
            account: account, accountID: accountID, granted: binding.granted, monitorOnly: binding.isMonitor && !enableControl)
        updated.excluded = binding.excluded
        updated.permitPhoneSwitch(binding.permitsPhoneSwitch)
        guards[pool] = updated
        for id in records.keys where records[id]?.poolID == pool {
            finishSample(id)
            records[id]?.disconnect()
        }
    }

    package mutating func allowPhoneSwitch(_ enabled: Bool, for binding: CodexGuard) throws {
        guard guards[binding.poolID] == binding, !binding.isMonitor, binding.environment == .daily,
              binding.environmentID != nil else { throw PoolIssue.outdated }
        guards[binding.poolID]?.permitPhoneSwitch(enabled)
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

    package mutating func confirmUnloaded(in binding: CodexGuard, loaded: Set<String>) throws {
        guard guards[binding.poolID] == binding, !binding.isMonitor else { throw PoolIssue.outdated }
        for (id, record) in records where record.poolID == binding.poolID && !loaded.contains(record.target.thread) {
            records[id]?.confirmUnloaded()
        }
    }

    package mutating func acknowledgeRotationInterrupt(_ event: Observation, binding: CodexGuard) throws {
        guard event.activity == .running, let record = records[event.target.id],
              record.observedTurn == event.turn, record.status == .running,
              record.failure == nil else { throw PoolIssue.outdated }
        _ = try checkRotationClaims([event], binding: binding)
        records[event.target.id]?.rotationInterrupt = event.turn
    }

    /// A stopped turn may be carried across a retry only if this guard had
    /// its interrupt acknowledged. The live snapshot itself stays unchanged.
    package func rotationContinuations(_ events: [Observation], binding: CodexGuard) -> [Observation] {
        events.compactMap { event in
            guard event.input != .queued, event.input != .editing,
                  let record = records[event.target.id], record.failure?.intent == nil else { return nil }
            let candidate: Observation
            if event.activity == .stopped, record.rotationInterrupt == event.turn {
                candidate = Observation(target: event.target, turn: event.turn, activity: .running, time: event.time)
            } else if event.activity == .authorizationFailure {
                guard record.matchesLoginFailure(event, in: binding) else { return nil }
                candidate = event
            } else {
                guard event.requiresHandoff,
                      event.activity == .running
                        ? record.observedTurn == event.turn && record.status == .running
                        : record.failure?.turn == event.turn else { return nil }
                candidate = event
            }
            guard (try? checkRotationClaims([candidate], binding: binding)) != nil else { return nil }
            return candidate
        }
    }

    /// A closed client has no live turn to interrupt. Carry only a recorded
    /// failure or acknowledged interruption, then recheck it on the new host.
    package func disconnectedContinuations(_ binding: CodexGuard, at time: Date) -> [Observation] {
        let events = records.values.compactMap { record -> Observation? in
            guard record.poolID == binding.poolID else { return nil }
            if let failure = record.disconnectedLoginFailure(at: time) { return failure }
            switch record.status {
            case .waiting, .missingProof, .disconnected, .cancelled, .running:
                if let failure = record.failure {
                    return Observation(target: record.target, turn: failure.turn,
                        activity: .exhausted(willRetry: false, terminal: true), time: time)
                }
                if let turn = record.rotationInterrupt {
                    return Observation(target: record.target, turn: turn, activity: .stopped, time: time)
                }
                return nil
            default: return nil
            }
        }
        return rotationContinuations(events, binding: binding)
    }

    /// A manual stop is never an instruction to resume. Only the exact live
    /// turns in this snapshot may be interrupted by the handoff.
    package func canRotate(pool: ResourcePool, account: Profile, host: String, observed: [Observation], at now: Date, manualRecovery: Bool = false) -> Bool {
        let expired = account.guardLoginExpired && (account.guardLoginExpiredAt ?? .distantFuture) <= now
        guard pool.mode == .codex, account.poolID == pool.id, account.source == nil,
            let binding = guards[pool.id], !binding.isMonitor, binding.accountID == account.id,
            binding.environmentID == pool.environmentID, (binding.environment == .isolated(account.id) || binding.environment == .daily),
            binding.host == host, binding.account == account.account,
            expired || account.current(at: now)?.lowForGuard == true,
            manualRecovery || expired || !rotationContinuations(observed, binding: binding).isEmpty,
            Set(observed.map { $0.target.thread }).count == observed.count,
            Set(observed.map(\.target)).count == observed.count,
            rotationTargets(pool: pool.id, observed: observed) != nil
        else { return false }
        return observed.allSatisfy { event in
            let target = event.target
            guard target.environment == binding.environment, target.host == binding.host,
                target.account == binding.account, !event.turn.isEmpty,
                event.activity.permitsRestart || event.activity == .running,
                !expired || event.input == .clear,
                event.input != .editing, event.input != .queued,
                let record = records[target.id], record.poolID == pool.id, record.failure?.intent == nil,
                record.status != .changed, record.status != .disconnected
            else { return false }
            if event.activity == .running {
                return record.status == .running && record.observedTurn == event.turn &&
                    (try? checkRotationClaims([event], binding: binding)) != nil
            }
            if event.activity == .priorAuthorizationFailure {
                return record.matchesPriorAuthorizationFailure(event, in: binding)
            }
            if event.activity == .authorizationFailure {
                return expired && record.matchesLoginFailure(event, in: binding) &&
                    (try? checkRotationClaims([event], binding: binding)) != nil
            }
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
            let binding = guards[pool], !binding.isMonitor, binding.environment == target.environment,
            binding.excluded?.contains(binding.exclusion(target)) != true,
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
        let record = records.removeValue(forKey: target.id)
        if let cursor = record?.meter, case .isolated = target.environment {
            rememberWindowUsage(cursor, for: target.windowUsageID)
        }
        if let pool = record?.poolID, var guardEntry = guards[pool] {
            var excluded = guardEntry.excluded ?? []
            excluded.insert(guardEntry.exclusion(target))
            guardEntry.excluded = excluded
            guards[pool] = guardEntry
        } else if case .isolated = target.environment { muted.insert(target.id) }
    }
    package mutating func pause(_ id: String, changed: Bool = false) {
        finishSample(id)
        if changed { records[id]?.invalidate() } else { records[id]?.disconnect() }
    }
    // A pause and a subsequent explicit resume are distinct actions. A new
    // turn, however, can only be started once from a given predecessor, even
    // across account changes, re-pairing, or a lost operation receipt.
    private func controlKey(_ target: Target, turn: String, interrupt: Bool) -> String {
        PrivateFiles.fingerprint(interrupt ? "pause" : "rotation", target.workspace, target.thread, turn)
    }

    package func phoneControlAvailable(_ target: Target, turn: String, interrupt: Bool) -> Bool {
        guard !turn.isEmpty, target.identified, let record = records[target.id], record.target == target,
              let pool = record.poolID, let binding = guards[pool], !binding.isMonitor,
              binding.host == target.host, binding.account == target.account, binding.environment == target.environment,
              record.observedTurn == turn, record.failure == nil else { return false }
        switch record.status {
        case .running: guard interrupt else { return false }
        case .cancelled, .resting, .completed, .ended: guard !interrupt else { return false }
        default: return false
        }
        return !submitted.contains(controlKey(target, turn: turn, interrupt: interrupt))
            && (interrupt || !submitted.contains(PrivateFiles.fingerprint(target.id, turn)))
    }

    package mutating func claimPhoneControl(_ target: Target, turn: String, interrupt: Bool) throws {
        guard phoneControlAvailable(target, turn: turn, interrupt: interrupt) else { throw PoolIssue.outdated }
        submitted.insert(controlKey(target, turn: turn, interrupt: interrupt))
    }

    mutating func prepare(_ target: Target, latest: Observation, reading: Reading, now: Date) -> Continuation? {
        let key = PrivateFiles.fingerprint(target.id, latest.turn)
        let continuationKey = controlKey(target, turn: latest.turn, interrupt: false)
        guard !submitted.contains(key), !submitted.contains(continuationKey) else {
            records[target.id]?.suppressReplay()
            return nil
        }
        guard let result = records[target.id]?.prepare(latest, reading: reading, now: now) else { return nil }
        submitted.insert(key)
        submitted.insert(continuationKey)
        return result
    }
    // Persist one claim per actual interrupted turn, independent of the
    // changing host, login and operation UUID. A lost acknowledgement must
    // survive a controller restart and cannot authorize a second submission.
    package func checkRotationClaims(_ events: [Observation], binding: CodexGuard) throws -> Set<String> {
        guard guards[binding.poolID] == binding, !binding.isMonitor else { throw PoolIssue.outdated }
        var keys = Set<String>()
        for event in events {
            let target = event.target
            guard event.requiresHandoff, !event.turn.isEmpty, target.identified,
                  event.activity != .authorizationFailure || records[target.id]?.matchesLoginFailure(event, in: binding) == true,
                  target.host == binding.host, target.account == binding.account,
                  target.environment == binding.environment, records[target.id]?.poolID == binding.poolID else {
                throw PoolIssue.outdated
            }
            let key = controlKey(target, turn: event.turn, interrupt: false)
            guard !submitted.contains(key), !submitted.contains(PrivateFiles.fingerprint(target.id, event.turn)),
                  !submitted.contains(controlKey(target, turn: event.turn, interrupt: true)),
                  keys.insert(key).inserted else { throw PoolIssue.outdated }
        }
        return keys
    }

    package mutating func claimRotation(_ events: [Observation], binding: CodexGuard) throws {
        let keys = try checkRotationClaims(events, binding: binding)
        submitted.formUnion(keys)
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

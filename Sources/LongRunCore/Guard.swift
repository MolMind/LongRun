import Foundation

package struct Target: Codable, Hashable, Sendable, Identifiable {
    package enum Environment: Codable, Hashable, Sendable { case daily, isolated(UUID) }
    package let environment: Environment
    package let host: String
    package let account: String
    package let workspace: String
    package let thread: String
    package var id: String {
        let scope: String =
            switch environment {
            case .daily: "daily"
            case .isolated(let profile): "isolated:" + profile.uuidString
            }
        return PrivateFiles.fingerprint(scope, host, account, workspace, thread)
    }

    package var windowUsageID: String {
        guard case .isolated(let profile) = environment else { return id }
        return PrivateFiles.fingerprint("window", profile.uuidString, account, workspace, thread)
    }
    package var identified: Bool {
        [host, account, workspace, thread].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    package init(environment: Environment, host: String, account: String, workspace: String, thread: String) {
        self.environment = environment
        self.host = host
        self.account = account
        self.workspace = workspace
        self.thread = thread
    }
}

package enum Activity: Equatable, Sendable {
    case running, resting, retrying, approval, answer, reviewing, stopped, ended, unknown, offline, activeUnverified
    /// A live, idle tab with a terminal login failure predating this guard.
    /// It stays in the inventory but never grants a continuation.
    case priorAuthorizationFailure
    /// An exact terminal unauthorized turn observed during a verified loss of
    /// the guarded login. Never treat it as a quota reset or a normal stop.
    case authorizationFailure
    case exhausted(willRetry: Bool, terminal: Bool)
    case finished(event: String)

    package var needsPerson: Bool { self == .approval || self == .answer }
    package var permitsRestart: Bool {
        switch self {
        case .stopped, .ended, .finished, .priorAuthorizationFailure, .authorizationFailure, .exhausted(false, true): true
        default: false
        }
    }
}

package struct Observation: Equatable, Sendable {
    package enum Input: Sendable { case clear, editing, queued, unavailable }
    package let target: Target
    package let turn: String
    package let activity: Activity
    package let time: Date
    package let completedAt: Date?
    package let input: Input
    // Hash of all verified model, effort, workspace, permissions & Persistent settings.
    package let settings: String?
    // A host-provided compare-and-start token. A timestamp or thread id is insufficient.
    package let revision: String?
    package let receipt: UUID?

    package init(
        target: Target, turn: String, activity: Activity, time: Date, input: Input = .unavailable,
        settings: String? = nil, revision: String? = nil, receipt: UUID? = nil, completedAt: Date? = nil
    ) {
        self.target = target
        self.turn = turn
        self.activity = activity
        self.time = time
        self.completedAt = completedAt
        self.input = input
        self.settings = settings
        self.revision = revision
        self.receipt = receipt
    }

    package var requiresHandoff: Bool {
        activity == .running || activity == .exhausted(willRetry: false, terminal: true)
            || (activity == .authorizationFailure && input == .clear && completedAt != nil)
    }

    package func isAuthorizationFailure(since grant: Date) -> Bool {
        activity == .authorizationFailure && input == .clear && !turn.isEmpty &&
            completedAt.map { $0.timeIntervalSince1970 > 0 && grant <= $0 && $0 <= time } == true
    }

    package func isPriorAuthorizationFailure(before grant: Date) -> Bool {
        activity == .priorAuthorizationFailure && target.environment == .daily && input == .clear
            && completedAt.map { $0.timeIntervalSince1970 > 0 && $0 < grant && $0 <= time } == true
    }

    package var permitsRestart: Bool { input == .clear && activity.permitsRestart && settings != nil }
}

package enum GuardStatus: Codable, Equatable, Sendable {
    case observing, running, resting, retrying, approval, answer, reviewing, disconnected
    case waiting(Date?), yielding, verifying, uncertain, cancelled, completed, ended
    case missingProof, changed, unknown, restored(Date), activeUnverified

    package var needsPerson: Bool {
        switch self {
        case .approval, .answer, .uncertain, .missingProof, .changed, .unknown: true
        default: false
        }
    }
    package var priority: Int {
        if needsPerson { return 0 }
        switch self {
        case .running, .restored: return 1
        case .waiting, .verifying, .yielding: return 2
        default: return 3
        }
    }
}

package enum Indicator: Equatable, Sendable {
    case idle, running(attention: Bool), waiting, attention
    package static func derive(_ states: [GuardStatus]) -> Self {
        let alert = states.contains(where: \.needsPerson)
        if states.contains(.running) { return .running(attention: alert) }
        if alert { return .attention }
        if states.contains(where: { if case .waiting = $0 { true } else { false } }) { return .waiting }
        return .idle
    }
}

package struct Continuation: Sendable, Equatable {
    package let target: Target
    package let failedTurn: String
    package let interrupted: Date
    package let settings: String
    package let revision: String
    package let id: UUID

    package var text: String {
        let when = interrupted.formatted(date: .abbreviated, time: .shortened)
        return """
            上一轮在 \(when) 因额度用完而中断。请先核对工作区、仍在运行的命令和已生效的操作。
            沿用原任务要求和权限，从未完成处继续。已完成的步骤不要重做。
            提交、推送、发布、删除、付款等操作若结果不明，请先核实，避免重复执行。
            """
    }
}

package struct GuardRecord: Codable, Sendable, Equatable {
    /// A session missing from one observation pass is safe to migrate only
    /// after its last persisted state proves that no work is running or waiting
    /// for a person. Unknown and active states remain blocking.
    var safeToRotateWhenUnobserved: Bool {
        if status == .disconnected, confirmedUnloaded == true, failure?.intent == nil { return true }
        guard failure == nil, lastTurnClosed == true else { return false }
        return status == .disconnected || status == .cancelled || status == .completed
    }

    package struct Failure: Codable, Sendable, Equatable {
        package let turn: String
        package let time: Date
        package let settings: String?
        package var intent: UUID?
        package var firstAvailable: Date?
    }
    package let target: Target
    package var poolID: UUID?
    package var meter: UsageCursor?
    package let granted: Date
    package let authorization: UUID
    package private(set) var status = GuardStatus.observing
    package private(set) var failure: Failure?
    package private(set) var lastConfirmed: Date?
    package private(set) var lastCompletion: String?
    package private(set) var lastRead: Date?
    /// Start of the currently running turn. This is separate from `granted`,
    /// which records when the session entered the guard.
    package private(set) var runningSince: Date?
    /// Only the latest observation can supply a turn for a phone action.
    /// An older journal has no such authority until it is observed again.
    package private(set) var observedTurn: String?
    // Set only after Codex acknowledges our exact turn/interrupt. A manual
    // stop or a transport timeout is never authority to continue a turn.
    package internal(set) var rotationInterrupt: String?
    // Absence from a complete live inventory is different from losing a
    // connection. It permits moving the binding, never starting a turn.
    private var confirmedUnloaded: Bool?

    mutating func confirmUnloaded() {
        guard status == .disconnected, failure?.intent == nil else { return }
        confirmedUnloaded = true
    }
    private var lastTerminal: Date?
    // A disconnect alone proves nothing. Older journals omit this evidence.
    private var lastTurnClosed: Bool?
    private struct ClosedTurn: Codable, Equatable, Sendable {
        let id: String
        let time: Date
    }
    private var closedTurn: ClosedTurn?
    private var loginFailure: ClosedTurn?

    /// Used only to match an already tracked turn when the live account reader
    /// has lost its login. It cannot authorize starting or interrupting a turn.
    package var lastGuardTurn: String? {
        observedTurn ?? rotationInterrupt ?? loginFailure?.id ?? failure?.turn ?? closedTurn?.id ?? meter?.turn
    }

    func matchesLoginFailure(_ event: Observation, in binding: CodexGuard) -> Bool {
        failure == nil && rotationInterrupt == nil && loginFailure?.id == event.turn &&
            loginFailure?.time == event.completedAt && event.isAuthorizationFailure(since: binding.granted)
    }

    func disconnectedLoginFailure(at time: Date) -> Observation? {
        guard let loginFailure, !invalidated, status == .ended || status == .disconnected else { return nil }
        return Observation(target: target, turn: loginFailure.id, activity: .authorizationFailure,
                           time: time, input: .clear, completedAt: loginFailure.time)
    }

    /// Unloading a finished tab can change its monitoring status to disconnected.
    /// Keep the original deadline without weakening any handoff checks.
    package var sessionDotUntil: Date? {
        guard lastTurnClosed == true, failure == nil else { return nil }
        switch status {
        case .ended, .completed, .cancelled, .disconnected:
            // Older journals have closure evidence but no completion timestamp.
            return (closedTurn?.time ?? lastObservation).map { $0 + 180 }
        default: return nil
        }
    }

    // A delayed replay of a previously handled interruption may arrive after a newer one.
    // Tombstones are local identifiers, discarded when guard is revoked.
    private var handledTurns: Set<String> = []
    private(set) var lastObservation: Date?
    private var invalidated = false

    package init(target: Target, granted: Date) {
        self.target = target
        self.granted = granted
        authorization = UUID()
    }

    /// Move a session to a replacement Codex environment without carrying an
    /// old turn's replay intent across the account boundary.
    package func migrated(to target: Target, pool: UUID) -> GuardRecord {
        var next = GuardRecord(target: target, granted: granted)
        next.poolID = pool
        next.meter = meter
        next.status = .disconnected
        next.lastConfirmed = lastConfirmed
        next.lastCompletion = lastCompletion
        next.lastRead = lastRead
        next.lastObservation = lastObservation
        next.lastTurnClosed = lastTurnClosed
        next.closedTurn = closedTurn
        return next
    }

    private mutating func cancel() {
        if let failure { handledTurns.insert(failure.turn) }
        failure = nil
    }

    func equivalentOnDisk(to previous: GuardRecord) -> Bool {
        var comparison = self
        comparison.lastObservation = previous.lastObservation
        return comparison == previous
    }

    mutating func suppressReplay() {
        guard failure?.intent == nil else { return }
        cancel()
        status = .uncertain
    }

    package mutating func disconnect() {
        guard !invalidated else { return }
        observedTurn = nil
        status = failure?.intent != nil ? .uncertain : .disconnected
    }

    package mutating func invalidate() {
        cancel()
        confirmedUnloaded = nil
        rotationInterrupt = nil
        observedTurn = nil
        invalidated = true
        status = .changed
    }

    /// A past reset is a cue to refresh, never evidence of available quota.
    package mutating func clearStaleCheck(at time: Date) {
        guard case .waiting(let planned?) = status, planned <= time else { return }
        status = .waiting(nil)
    }

    /// The caller supplies an authoritative latest observation, not an untrusted event replay.
    package mutating func observe(_ sample: Observation) {
        guard !invalidated else { return }
        guard sample.target == target, target.identified else { invalidate(); return }
        guard sample.activity != .offline else { disconnect(); return }
        guard sample.time >= (lastObservation ?? .distantPast) else { return }
        if sample.activity == .priorAuthorizationFailure || sample.activity == .authorizationFailure,
           failure != nil || rotationInterrupt != nil {
            // An old observation cannot settle a newer submission or interrupt.
            status = failure?.intent == nil ? .unknown : .uncertain
            observedTurn = nil
            return
        }
        confirmedUnloaded = nil
        if rotationInterrupt != sample.turn || (sample.activity != .running && sample.activity != .stopped)
            || sample.input == .queued || sample.input == .editing {
            rotationInterrupt = nil
        }
        if case .exhausted = sample.activity, handledTurns.contains(sample.turn) { return }
        let previousClose = closedTurn
        loginFailure = nil
        closedTurn = nil
        lastTurnClosed = nil
        observedTurn = nil
        guard !sample.turn.isEmpty else { status = .unknown; return }
        if let pending = failure, let intent = pending.intent {
            if sample.turn != pending.turn && sample.receipt == intent && sample.activity != .unknown {
                lastConfirmed = sample.time
                cancel()
            } else if sample.activity == .stopped || (sample.turn != pending.turn && sample.receipt != nil) {
                cancel()
            } else {
                status = sample.input == .queued && sample.turn == pending.turn ? .verifying : .uncertain
                return
            }
        }
        if let pending = failure, sample.turn != pending.turn { cancel() }
        if sample.input != .queued, sample.input != .editing { observedTurn = sample.turn }
        lastObservation = sample.time
        if sample.activity == .running {
            if status != .running { runningSince = sample.time }
        } else if status == .running {
            runningSince = nil
        }
        switch sample.activity {
        case .exhausted(false, true):
            if failure == nil {
                guard !handledTurns.contains(sample.turn), sample.time > (lastTerminal ?? .distantPast) else { return }
                let ended = sample.completedAt ?? sample.time
                guard ended <= sample.time else { status = .unknown; return }
                failure = Failure(turn: sample.turn, time: ended, settings: sample.settings)
                lastTerminal = sample.time
            }
            if sample.input == .editing || sample.input == .queued {
                status = .yielding
            } else if let original = failure?.settings, let current = sample.settings, original != current {
                invalidate()
            } else if case .waiting = status {
                return
            } else {
                status = .waiting(nil)
            }
        case .retrying, .exhausted(true, _): status = .retrying
        case .exhausted(false, false), .unknown: status = .unknown
        case .running: cancel(); status = .running
        case .activeUnverified: status = .activeUnverified
        case .resting: status = .resting
        case .reviewing: status = .reviewing
        case .approval: status = .approval
        case .answer: status = .answer
        case .stopped: handledTurns.insert(sample.turn); cancel(); status = .cancelled
        case .authorizationFailure:
            observedTurn = nil
            guard let end = sample.completedAt, sample.input == .clear,
                  end.timeIntervalSince1970 > 0, end <= sample.time, !handledTurns.contains(sample.turn)
            else { status = .unknown; return }
            loginFailure = ClosedTurn(id: sample.turn, time: end)
            status = .ended
        case .priorAuthorizationFailure:
            // Never expose an old login failure as a phone follow-up or as a
            // successfully completed task. Keep unresolved claims blocking.
            observedTurn = nil
            guard failure == nil, sample.isPriorAuthorizationFailure(before: granted) else {
                status = .unknown
                return
            }
            status = .ended
        case .ended: handledTurns.insert(sample.turn); cancel(); status = .ended
        case .finished(let event):
            handledTurns.insert(sample.turn)
            cancel()
            if !event.isEmpty { lastCompletion = event; status = .completed } else { status = .ended }
        case .offline: disconnect()
        }
        if status == .ended || status == .cancelled || status == .completed {
            lastTurnClosed = sample.input != .queued && sample.input != .editing
            let firstSeen = previousClose?.id == sample.turn ? previousClose?.time ?? sample.time : sample.time
            let reported = sample.completedAt.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
            closedTurn = ClosedTurn(id: sample.turn, time: min(firstSeen, reported ?? sample.time))
        }
    }

    func matchesPriorAuthorizationFailure(_ event: Observation, in binding: CodexGuard) -> Bool {
        status == .ended && failure == nil && observedTurn == nil && lastTurnClosed == true
            && closedTurn?.id == event.turn && closedTurn?.time == event.completedAt
            && event.isPriorAuthorizationFailure(before: binding.granted)
    }

    /// The result is usable only after the updated ledger has been committed.
    package mutating func prepare(_ latest: Observation, reading: Reading, now: Date) -> Continuation? {
        observe(latest)
        guard !invalidated, latest.time <= now, let pending = failure, pending.intent == nil,
            latest.turn == pending.turn, latest.time >= (lastObservation ?? .distantPast),
            latest.activity == .exhausted(willRetry: false, terminal: true),
            case .waiting = status
        else { return nil }
        guard reading.account == target.account else { invalidate(); return nil }
        guard reading.checked <= now, reading.checked > pending.time, reading.checked > (lastRead ?? .distantPast),
            reading.usable(at: now, for: target.account)
        else {
            status = .waiting(reading.fresh(at: now) ? reading.nextCheck : nil)
            return nil
        }
        if failure?.firstAvailable == nil { failure?.firstAvailable = reading.checked }
        guard latest.input == .clear, let settings = pending.settings, settings == latest.settings,
            !settings.isEmpty, let revision = latest.revision, !revision.isEmpty
        else {
            status = .missingProof
            return nil
        }
        let id = UUID()
        lastRead = reading.checked
        failure?.intent = id
        status = .verifying
        return Continuation(
            target: target, failedTurn: pending.turn, interrupted: pending.time,
            settings: settings, revision: revision, id: id)
    }
}

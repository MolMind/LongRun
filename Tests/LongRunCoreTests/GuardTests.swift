import Foundation
import Testing
@testable import LongRunCore

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let original = Target(environment: .daily, host: "app", account: "a", workspace: "w", thread: "one")
private let limit = Activity.exhausted(willRetry: false, terminal: true)
private let turn = "first"

private func event(
    _ activity: Activity = limit, target: Target = original, turn: String = turn, time: Date = start,
    input: Observation.Input = .clear, settings: String? = "settings",
    revision: String? = "r", receipt: UUID? = nil
) -> Observation {
    Observation(
        target: target, turn: turn, activity: activity, time: time, input: input, settings: settings,
        revision: revision, receipt: receipt)
}

private func reading(_ date: Date, short: Double = 80, week: Double = 40, allowed: Bool? = true, account: String = "a")
    -> Reading
{
    Reading(
        account: account, checked: date,
        windows: [
            .init(id: "s", minutes: 300, remaining: short, reset: date + 7200),
            .init(id: "w", minutes: 10080, remaining: week, reset: date + 86400),
        ], allowed: allowed)
}

@MainActor private final class TestHost: GuardProvider {
    var sample = event()
    var read = reading(start + 7200)
    var attempts: [Continuation] = []
    var onRead: (() throws -> Void)?
    var onStart: ((Continuation) throws -> Void)?
    var available = true
    var samples = 0
    func current(_ target: Target) async throws -> Observation {
        guard available else { throw URLError(.notConnectedToInternet) }
        samples += 1
        return sample
    }
    func quota(_ target: Target) async throws -> Reading {
        try onRead?()
        return read
    }
    func startIfUnchanged(_ action: Continuation) async throws {
        guard action.revision == sample.revision, action.target == sample.target, action.failedTurn == sample.turn,
            sample.input == .clear
        else { throw StorageError.invalid }
        attempts.append(action)
        try onStart?(action)
    }
}

@MainActor struct GuardTests {
    @Test func dotDeadlineSurvivesPollingRestartAndRotation() throws {
        var record = GuardRecord(target: original, granted: start)
        record.observe(event(.ended))
        record.observe(event(.ended, time: start + 120))
        #expect(record.sessionDotUntil == start + 180)
        record.disconnect()
        record = try JSONDecoder().decode(GuardRecord.self, from: JSONEncoder().encode(record))
        record = record.migrated(to: original, pool: UUID())
        #expect(record.sessionDotUntil == start + 180)
        record.observe(event(.finished(event: "final"), turn: "next", time: start + 200))
        #expect(record.sessionDotUntil == start + 380)
        record.observe(event(.running, turn: "again", time: start + 201))
        record.disconnect()
        #expect(record.sessionDotUntil == nil)
    }

    @Test func onlyCleanTerminalStatesExpire() {
        for activity: Activity in [.ended, .finished(event: "done"), .stopped] {
            var record = GuardRecord(target: original, granted: start)
            record.observe(Observation(target: original, turn: turn, activity: activity, time: start, completedAt: start - 170))
            #expect(record.sessionDotUntil == start + 10)
            record.observe(event(activity, time: start + 5, input: .queued))
            #expect(record.sessionDotUntil == nil)
            record.disconnect()
            #expect(record.sessionDotUntil == nil)
        }
        for activity: Activity in [.running, .answer, .approval, .resting, .retrying, .unknown, limit] {
            var record = GuardRecord(target: original, granted: start)
            record.observe(event(.ended))
            record.observe(event(activity, turn: "next", time: start + 120))
            #expect(record.sessionDotUntil == nil)
            record.observe(event(.offline, turn: "next", time: start + 121))
            #expect(record.sessionDotUntil == nil)
        }
    }

    @Test func newFailureDuringQuotaReadRequiresIndependentRecheck() async throws {
        let journal = try WatchJournal()
        let host = TestHost()
        let loop = GuardLoop(journal: journal)
        try journal.update { $0.grant(original, at: start) }
        host.onRead = { [weak host] in
            host?.sample = event(turn: "manual-then-failed", time: start + 7100)
        }
        try await loop.check(original, with: host) { start + 7200 }
        #expect(host.attempts.isEmpty)
        #expect(journal.state.records[original.id]?.failure?.turn == "manual-then-failed")
        host.onRead = nil
        host.read = reading(start + 7300, week: 0, allowed: false)
        try await loop.check(original, with: host) { start + 7300 }
        #expect(host.attempts.isEmpty)
        host.read = reading(start + 94000)
        try await loop.check(original, with: host) { start + 94000 }
        #expect(host.attempts.map(\.failedTurn) == ["manual-then-failed"])
    }

    @Test func repeatedObservationsDoNotRewriteOrRecountUnchangedState() throws {
        var state = WatchState()
        state.grant(original, at: start)
        state.records[original.id]?.observe(event())
        let before = state
        state.records[original.id]?.observe(event(time: start + 5))
        #expect(!state.requiresCommit(after: before))
        state.records[original.id]?.observe(event(.approval, time: start + 6))
        #expect(state.requiresCommit(after: before))
    }

    @Test func runningDurationStartsAtTheCurrentTurnAndResetsAfterLeavingIt() {
        var record = GuardRecord(target: original, granted: start)
        record.observe(event(.running, time: start + 10))
        #expect(record.runningSince == start + 10)
        record.observe(event(.running, time: start + 20))
        #expect(record.runningSince == start + 10)
        record.observe(event(.resting, time: start + 30))
        #expect(record.runningSince == nil)
        record.observe(event(.running, time: start + 40))
        #expect(record.runningSince == start + 40)
    }

    @Test func futureClockAndUnknownSettingsCannotTriggerResume() {
        var record = GuardRecord(target: original, granted: start)
        record.observe(event())
        let result = record.prepare(event(time: start + 60), reading: reading(start + 30), now: start + 30)
        #expect(result == nil)
        #expect(record.failure?.intent == nil)
        let attempt = record.prepare(
            event(time: start + 80, settings: nil), reading: reading(start + 80), now: start + 80)
        #expect(attempt == nil)
        #expect(record.status == .missingProof)
    }

    @Test func p0cShortResetWeeklyBlockWakeAndOneReceipt() async throws {
        let journal = try WatchJournal()
        try journal.update { $0.grant(original, at: start) }
        let loop = GuardLoop(journal: journal)
        let h = TestHost()
        var now = start + 20
        h.read = reading(now, short: 0, allowed: false)
        try await loop.check(original, with: h) { now }
        #expect(journal.state.records[original.id]?.status == .waiting(now + 7200))
        now += 7200
        h.read = reading(now, week: 0, allowed: false)
        try await loop.check(original, with: h) { now }
        #expect(journal.state.records[original.id]?.status == .waiting(now + 86400))
        #expect(h.attempts.isEmpty)
        now += 90000
        h.available = false
        await #expect(throws: URLError.self) { try await loop.check(original, with: h) { now } }
        h.available = true
        h.read = reading(now)
        h.onStart = { action in h.sample = event(.running, turn: "second", time: now + 1, receipt: action.id) }
        try await loop.check(original, with: h) { now }
        #expect(h.attempts.count == 1)
        #expect(journal.state.records[original.id]?.lastConfirmed == now + 1)
        #expect(journal.state.records[original.id]?.failure == nil)
        h.sample = event()
        try await loop.check(original, with: h) { now }
        #expect(h.attempts.count == 1)
    }

    @Test func dailyQuotaRecoveryWithoutEditorOrAtomicStartProofNeverWrites() async throws {
        // A live desktop may have a draft that is invisible to the observing client.
        // Exercise each missing guarantee on its own, even when all other checks pass.
        let cases: [(Observation.Input, String?)] = [(.unavailable, nil), (.clear, nil), (.unavailable, "r")]
        for (input, revision) in cases {
            let journal = try WatchJournal()
            try journal.update { $0.grant(original, at: start) }
            let loop = GuardLoop(journal: journal)
            let host = TestHost()
            var now = start + 10
            host.sample = event(time: start, input: input, revision: revision)
            host.read = reading(now, short: 0, allowed: false)
            try await loop.check(original, with: host) { now }
            #expect(journal.state.records[original.id]?.status == .waiting(now + 7200))
            now += 7200
            for _ in 0..<2 {
                host.sample = event(time: now, input: input, revision: revision)
                host.read = reading(now)
                try await loop.check(original, with: host) { now }
                #expect(journal.state.records[original.id]?.status == .missingProof)
                #expect(journal.state.records[original.id]?.failure?.intent == nil)
                now += 1
            }
            // If the user resumes manually, a delayed replay of the old failure must be harmless.
            host.sample = event(.running, turn: "manual", time: now)
            try await loop.check(original, with: host) { now }
            host.sample = event(time: now + 1)
            host.read = reading(now + 1)
            try await loop.check(original, with: host) { now + 1 }
            #expect(host.attempts.isEmpty)
            #expect(journal.state.records[original.id]?.failure == nil)
            #expect(journal.state.records[original.id]?.status == .running)
        }
    }

    @Test func p0dRevokedOrChangedDuringRead() async throws {
        for sample in [
            event(.running, turn: "manual"), event(.stopped), event(input: .editing),
            event(input: .queued), event(input: .unavailable), event(settings: "changed"),
            event(revision: nil), event(.approval), event(.answer), event(.resting),
            event(.retrying), event(.offline), event(.unknown), event(.ended), event(.reviewing),
            event(target: .init(environment: .daily, host: "app", account: "b", workspace: "w", thread: "one")),
            event(target: .init(environment: .daily, host: "different", account: "a", workspace: "w", thread: "one")),
            event(target: .init(environment: .daily, host: "app", account: "a", workspace: "other", thread: "one")),
            event(target: .init(environment: .daily, host: "app", account: "a", workspace: "w", thread: "two")),
        ] {
            let journal = try WatchJournal()
            try journal.update { $0.grant(original, at: start) }
            let host = TestHost()
            host.onRead = { host.sample = sample }
            try await GuardLoop(journal: journal).check(original, with: host) { start + 7200 }
            #expect(host.attempts.isEmpty)
        }
        let journal = try WatchJournal()
        try journal.update { $0.grant(original, at: start) }
        let host = TestHost()
        host.onRead = { try journal.update { $0.revoke(original) } }
        try await GuardLoop(journal: journal).check(original, with: host) { start + 7200 }
        #expect(host.attempts.isEmpty)
        #expect(journal.state.records.isEmpty)
    }

    @Test func p6bIntentSurvivesRestartAndQueueIsNotExecution() async throws {
        let root = try PrivateFiles.directory(URL.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "watch.json")
        let h = TestHost()
        do {
            let j = try WatchJournal(url: url)
            try j.update {
                $0.grant(original, at: start); $0.records[original.id]?.observe(event())
            }
            #expect(throws: StorageError.self) { try WatchJournal(url: url) }
        }
        do {
            let j = try WatchJournal(url: url)
            h.onStart = { _ in throw URLError(.networkConnectionLost) }
            await #expect(throws: URLError.self) {
                try await GuardLoop(journal: j).check(original, with: h) { start + 7200 }
            }
            #expect(j.state.records[original.id]?.status == .uncertain)
        }
        let j = try WatchJournal(url: url)
        let loop = GuardLoop(journal: j)
        let action = try #require(h.attempts.first)
        h.sample = event(input: .queued)
        try await loop.check(original, with: h)
        #expect(j.state.records[original.id]?.status == .verifying)
        h.sample = event(.running, turn: "two", time: start + 7300)
        try await loop.check(original, with: h)
        #expect(j.state.records[original.id]?.lastConfirmed == nil)
        h.sample = event(.running, turn: "two", time: start + 7300, receipt: action.id)
        try await loop.check(original, with: h)
        #expect(j.state.records[original.id]?.lastConfirmed == start + 7300)
        #expect(h.attempts.count == 1)
        let json = try String(contentsOf: url, encoding: .utf8)
        #expect(!json.contains(action.text))
        try j.update { $0.revoke(original) }
        #expect(j.state.records.isEmpty)
    }

    @Test func p4StateAndNotificationReplay() throws {
        var state = WatchState()
        state.grant(original, at: start)
        let states: [(Activity, GuardStatus)] = [
            (.running, .running), (.approval, .approval), (.reviewing, .reviewing), (.answer, .answer),
            (.resting, .resting),
            (.retrying, .retrying), (.ended, .ended), (.stopped, .cancelled), (.unknown, .unknown),
            (.offline, .disconnected),
            (.activeUnverified, .activeUnverified), (.exhausted(willRetry: true, terminal: true), .retrying),
            (.exhausted(willRetry: false, terminal: false), .unknown),
        ]
        for i in 0..<39 {
            let (activity, status) = states[i % states.count]
            state.records[original.id]?.observe(event(activity, turn: "t\(i)", time: start + Double(i)))
            #expect(state.records[original.id]?.status == status)
            #expect(state.records[original.id]?.failure == nil)
            #expect(state.records[original.id]?.lastCompletion == nil)
        }
        #expect(Indicator.derive([.resting, .reviewing, .retrying, .activeUnverified]) == .idle)
        #expect(Indicator.derive([.answer, .running]) == .running(attention: true))
        #expect(Indicator.derive([.answer, .disconnected]) == .attention)
        #expect(Indicator.derive([.waiting(nil)]) == .waiting)
        state.records[original.id]?.observe(event(.finished(event: "done"), time: start + 100))
        #expect(Bool(state.notifyOnce(.completed, target: original, event: "done")))
        state = try JSONDecoder().decode(WatchState.self, from: JSONEncoder().encode(state))
        #expect(Bool(!state.notifyOnce(.completed, target: original, event: "done")))
        #expect(Bool(state.markExhaustion(scope: original.account, allExhausted: true)))
        #expect(Bool(!state.markExhaustion(scope: original.account, allExhausted: true)))
        #expect(Bool(!state.markExhaustion(scope: original.account, allExhausted: false)))
        #expect(Bool(state.markExhaustion(scope: original.account, allExhausted: true)))
    }

    @Test func immediateNextInterruptionRequiresNewAvailability() throws {
        var r = GuardRecord(target: original, granted: start)
        let previous = reading(start + 20)
        let intent = r.prepare(event(), reading: previous, now: start + 21)
        let first = try #require(intent)
        let next = event(turn: "second", time: start + 22, receipt: first.id)
        #expect(r.prepare(next, reading: previous, now: start + 22) == nil)
        #expect(r.prepare(next, reading: reading(start + 23), now: start + 23) != nil)
    }
}

extension GuardTests {
    @Test func dailyAlwaysNeedsExplicitGrantAndStaleGrantCannotRestart() async throws {
        let journal = try WatchJournal()
        try journal.update { state in
            state.grant(original, at: start, automatic: true)
            state.grant(.init(environment: .daily, host: "", account: "a", workspace: "w", thread: "two"), at: start)
        }
        #expect(journal.state.records.isEmpty)
        let host = TestHost()
        try journal.update { $0.grant(original, at: start) }
        host.onRead = {
            try journal.update {
                $0.revoke(original)
                $0.grant(original, at: start)
            }
        }
        try await GuardLoop(journal: journal).check(original, with: host) { start + 7200 }
        #expect(host.attempts.isEmpty)
        #expect(journal.state.records[original.id]?.failure == nil)
    }

    @Test func delayedOldTerminalDoesNotCancelNewInterruption() throws {
        var record = GuardRecord(target: original, granted: start)
        let intent = record.prepare(event(), reading: reading(start + 1), now: start + 1)
        let id = try #require(intent?.id)
        record.observe(event(turn: "second", time: start + 10, receipt: id))
        record.observe(event(time: start + 20))
        #expect(record.failure?.turn == "second")
        let next = record.prepare(
            event(turn: "second", time: start + 21), reading: reading(start + 21), now: start + 21)
        #expect(next?.failedTurn == "second")
    }

    @Test func approvalInOneDoesNotBlockAnotherAndStopIsPerThread() throws {
        var state = WatchState()
        let profile = UUID()
        let first = Target(
            environment: .isolated(profile), host: "fixture", account: "a", workspace: "shared", thread: "A")
        let second = Target(
            environment: .isolated(profile), host: "fixture", account: "a", workspace: "shared", thread: "B")
        state.grant(first, at: start, automatic: true)
        state.grant(second, at: start, automatic: true)
        state.records[first.id]?.observe(event(.approval, target: first))
        let action = state.records[second.id]?.prepare(
            event(target: second), reading: reading(start + 1), now: start + 1)
        #expect(action?.target == second)
        #expect(state.records[first.id]?.status == .approval)
        state.revoke(second)
        state.grant(second, at: start + 3, automatic: true)
        #expect(state.records[second.id] == nil)
        #expect(state.records[first.id]?.status == .approval)
    }

    @Test func failedWriteRollsBackBeforeExternalAction() async throws {
        let root = try PrivateFiles.directory(URL.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "ledger.json")
        let journal = try WatchJournal(url: file)
        let host = TestHost()
        try journal.update { $0.grant(original, at: start) }
        host.onRead = { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
        await #expect(throws: StorageError.self) {
            try await GuardLoop(journal: journal).check(original, with: host) { start + 7200 }
        }
        #expect(host.attempts.isEmpty)
        #expect(journal.state.records[original.id]?.failure?.intent == nil)
    }
}

extension GuardTests {
    @Test func localReviewRetainsNoConversationTextAndExpires() async throws {
        let journal = try WatchJournal()
        try journal.update { $0.grant(original, at: start) }
        let loop = GuardLoop(journal: journal)
        let h = TestHost()
        h.onStart = { [weak h] action in
            h?.sample = event(.running, turn: "2", time: start + 7211, receipt: action.id)
        }
        try await loop.check(original, with: h) { start + 7200 }
        try await loop.check(original, with: h) { start + 7200 }
        let summary = try #require(journal.state.review.last)
        #expect(summary.interruptions == 1)
        #expect(summary.confirmed == 1)
        #expect(summary.intents == 1)
        #expect(summary.duplicateIntents == 0)
        #expect(summary.confirmationSeconds == [11])
        let encoded = try String(decoding: JSONEncoder().encode(summary), as: UTF8.self)
        #expect(!encoded.contains(original.id) && !encoded.contains(original.thread))
        var newer = journal.state
        newer.recordChanges(from: journal.state, at: Date() + 15 * 86400)
        #expect(newer.review.isEmpty)
    }
}

extension GuardTests {
    @Test func revokingAndRegrantingCannotReplayAnUnknownSubmission() async throws {
        let journal = try WatchJournal()
        let host = TestHost()
        let loop = GuardLoop(journal: journal)
        try journal.update { $0.grant(original, at: start) }
        try await loop.check(original, with: host) { start + 7200 }
        #expect(host.attempts.count == 1)
        try journal.update {
            $0.revoke(original)
            $0.grant(original, at: start + 8000)
        }
        host.read = reading(start + 8100)
        try await loop.check(original, with: host) { start + 8100 }
        #expect(host.attempts.count == 1)
        #expect(journal.state.records[original.id]?.status == .uncertain)
    }
}

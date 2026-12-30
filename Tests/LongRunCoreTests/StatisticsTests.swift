import Foundation
import Testing
@testable import LongRunCore

struct StatisticsTests {
    let target = Target(environment: .daily, host: "local", account: "a", workspace: "b", thread: "c")
    let start = Date(timeIntervalSince1970: 20_000 * 86400 - 20)

    func sample(
        _ state: inout WatchState, _ seconds: Double, _ tokens: Int?,
        turn: String = "one", activity: Activity = .running, old: Bool = false, queried: Bool = true,
        source: UsageSource = .estimate
    ) {
        let previous = state.records[target.id]?.status ?? .observing
        let event = Observation(target: target, turn: turn, activity: activity, time: start + seconds)
        state.records[target.id]?.observe(event)
        state.measure(
            event, previous: previous, created: old ? start - 1000 : start,
            queried: queried, total: tokens, source: source)
    }

    @Test func liveDurationIsReadOnlyAndIncludesGuardedWaiting() throws {
        var state = WatchState()
        state.grant(target, at: start)
        #expect(state.records[target.id]?.displayedDuration(at: start + 3) == 3)
        sample(&state, 4.75, nil)
        let saved = state
        #expect(state.records[target.id]?.displayedDuration(at: start + 8.25) == 8)
        #expect(state == saved)
        sample(&state, 10.25, nil, activity: .exhausted(willRetry: false, terminal: true))
        #expect(state.records[target.id]?.status == .waiting(nil))
        #expect(state.records[target.id]?.displayedDuration(at: start + 18) == 18)
        state = try JSONDecoder().decode(WatchState.self, from: JSONEncoder().encode(state))
        sample(&state, 22.5, nil, turn: "two", activity: .running)
        sample(&state, 25, nil, turn: "two", activity: .finished(event: "done"))
        #expect(state.records[target.id]?.displayedDuration(at: start + 100_000) == 25)
        #expect(state.review.map { $0.usage?.seconds } == [20, 5])
    }

    @Test func pausedGuardKeepsConfirmedTimeAndExcludesGaps() {
        var state = WatchState()
        state.grant(target, at: start)
        sample(&state, 0, nil)
        sample(&state, 17, nil, queried: false)
        #expect(state.records[target.id]?.meter?.duration == 0)
        state.pause(target.id)
        state.pause(target.id)
        #expect(state.records[target.id]?.displayedDuration(at: start + 300) == 17)
        sample(&state, 301, nil)
        #expect(state.records[target.id]?.displayedDuration(at: start + 311) == 27)
        #expect(state.records[target.id]?.displayedDuration(at: start + 392) == 17)
        sample(&state, 392, nil)
        sample(&state, 397, nil, activity: .unknown)
        #expect(state.records[target.id]?.displayedDuration(at: start + 402) == 22)
        sample(&state, 410, nil)
        sample(&state, 422, nil, queried: false)
        state.revoke(target)
        #expect(state.review.compactMap { $0.usage?.seconds }.reduce(0, +) == 34)
    }

    @Test func midnightAndDeduplication() throws {
        var state = WatchState()
        state.grant(target, at: start)
        sample(&state, 0, 120)
        sample(&state, 60, 160)
        state = try JSONDecoder().decode(WatchState.self, from: JSONEncoder().encode(state))
        sample(&state, 70, 160)
        sample(&state, 75, 155, turn: "two")
        sample(&state, 80, 180, turn: "two")
        #expect(state.review.map { $0.usage?.seconds } == [20, 60])
        #expect(state.review.map { $0.usage?.requests } == [1, 1])
        #expect(state.review.map { $0.usage?.tokens } == [120, 60])
    }

    @Test func missingUsageAndGaps() {
        var state = WatchState()
        state.grant(target, at: start)
        sample(&state, 0, nil, old: true)
        sample(&state, 4, 400, old: true)
        #expect(state.review.first?.usage?.tokens == nil)
        sample(&state, 200, 440, activity: .ended, old: true)
        sample(&state, 250, nil, activity: .ended, old: true)
        #expect(state.review.compactMap { $0.usage?.seconds }.reduce(0, +) == 4)
        #expect(state.review.last?.usage?.tokens == 40)
        state.revoke(target)
        #expect(state.records.isEmpty)
        #expect(state.review.last?.usage?.tokens == 40)
    }

    @Test func independentUsageSurvivesRestartAndTransitionsWithoutCountingTwice() throws {
        let isolated = Target(environment: .isolated(UUID()), host: "owned", account: "a", workspace: "b", thread: "c")
        var state = WatchState()
        func event(_ offset: Double, _ turn: String) -> Observation {
            Observation(target: isolated, turn: turn, activity: .running, time: start + offset)
        }
        state.measureWindow(event(5, "one"), launched: start, created: start, queried: true, total: 100)
        #expect(state.records.isEmpty)
        #expect(state.review.first?.usage?.seconds == 0)
        state = try JSONDecoder().decode(WatchState.self, from: JSONEncoder().encode(state))
        state.grant(isolated, at: start + 6)
        state.records[isolated.id]?.observe(event(7, "one"))
        state.measure(event(7, "one"), previous: .observing, created: start, queried: true, total: 100)
        state.revoke(isolated)
        state.measureWindow(event(8, "two"), launched: start + 8, created: start, queried: true, total: 135)
        #expect(state.review.first?.usage?.requests == 2)
        #expect(state.review.first?.usage?.tokens == 135)
        #expect(state.review.first?.usage?.seconds == 1)
    }

    @Test func poolHistoryDoesNotRequireAnObservedThread() throws {
        let pool = UUID()
        var state = WatchState()
        let empty = state
        try state.bindCodex(pool: pool, environment: .daily, host: "local", account: "a", at: start)
        state.recordChanges(from: empty, at: start)
        let guarded = state
        state.revokeCodex(pool)
        state.recordChanges(from: guarded, at: start + 3)
        #expect(state.records.isEmpty)
        #expect(state.review.first?.guardsStarted == 1)
        #expect(state.review.first?.guardsStopped == 1)
    }

    @Test func previewIncludesLiveTimeAcrossMidnightAndFreezesOnDisconnect() {
        var state = WatchState()
        state.grant(target, at: start)
        sample(&state, 2.5, nil)
        sample(&state, 11, nil, queried: false)
        let durable = state
        #expect(state.displayedReview(at: start + 26).map { $0.usage?.seconds } == [20, 6])
        #expect(state.records[target.id]?.displayedDuration(at: start + 26) == 26)
        #expect(state == durable)
        state.pause(target.id)
        #expect(state.displayedReview(at: start + 40).map { $0.usage?.seconds } == [11])
        #expect(state.records[target.id]?.displayedDuration(at: start + 40) == 11)
    }

    @Test func indexedOldThreadBaselineDuplicateAndAccountHandoff() throws {
        var state = WatchState()
        let pool = UUID()
        try state.bind(target, to: pool, at: start)
        sample(&state, 0, nil, old: true)
        sample(&state, 1, 200_000_000, old: true, source: .index)
        #expect(state.review.first?.usage?.tokens == nil)
        sample(&state, 16, 200_000_050, old: true, source: .index)
        sample(&state, 17, 200_000_050, old: true, source: .index)
        sample(&state, 18, 10, old: true, source: .index)
        sample(&state, 21, nil, old: true, source: .index)
        sample(&state, 25, nil, old: true, queried: false)
        state = try JSONDecoder().decode(WatchState.self, from: JSONEncoder().encode(state))
        let moved = Target(environment: .daily, host: "new", account: "b", workspace: target.workspace, thread: target.thread)
        try state.switchCodex(pool: pool, accountID: UUID(), account: moved.account, host: moved.host)
        try state.migrateCodexSessions([target.thread: moved], pool: pool)
        let next = Observation(target: moved, turn: "two", activity: .running, time: start + 29)
        state.records[moved.id]?.observe(next)
        state.measure(next, previous: .disconnected, created: start - 1000, queried: true, total: 200_000_090, source: .index)
        #expect(state.review.map { $0.usage?.tokens } == [50, 40])
        #expect(state.review.map { $0.usage?.requests } == [1, 1])
        #expect(state.records[moved.id]?.meter?.duration == 25)
        #expect(state.review.map { $0.usage?.seconds } == [20, 5])
    }

    @Test func switchingToLocalIndexDoesNotCountTwoDifferentEstimates() throws {
        var state = WatchState()
        state.grant(target, at: start)
        sample(&state, 0, 123)
        sample(&state, 2, 122_000, source: .index)
        sample(&state, 8, 122_014, source: .index)
        #expect(state.review.first?.usage?.tokens == 137)
        let new = Observation(target: target, turn: "two", activity: .running, time: start + 9)
        #expect(state.records[target.id]?.meter?.queryPriority(for: new, at: start + 9) != nil)
    }

    @Test func finalIndexedReadingAllowsForDelayedLogFlush() throws {
        var state = WatchState()
        state.grant(target, at: start)
        sample(&state, 0, 100, source: .index)
        let active = Observation(target: target, turn: "one", activity: .running, time: start)
        let done = Observation(target: target, turn: "one", activity: .ended, time: start + 3)
        let cursor = try #require(state.records[target.id]?.meter)
        #expect(cursor.queryPriority(for: active, at: start + 1) == nil)
        #expect(cursor.queryPriority(for: active, at: start + 15) != nil)
        #expect(cursor.queryPriority(for: done, at: start + 3) != nil)
        sample(&state, 3, 100, activity: .ended, source: .index)
        #expect(state.records[target.id]?.meter?.queryPriority(for: done, at: start + 63) != nil)
        sample(&state, 63, 115, activity: .ended, source: .index)
        #expect(state.records[target.id]?.meter?.queryPriority(for: done, at: start + 150) == nil)
        #expect(state.review.compactMap { $0.usage?.tokens }.reduce(0,+) == 115)
        #expect(state.records[target.id]?.meter?.duration == 3)
    }

    @Test func temporaryIndexFailureDoesNotMixCountersOrBlockPermanentFallback() throws {
        var state = WatchState()
        state.grant(target, at: start)
        sample(&state, 0, 500, source: .index)
        sample(&state, 15, nil, source: .index)
        let cursor = try #require(state.records[target.id]?.meter)
        #expect(!cursor.permitsEstimate(at: start + 30))
        #expect(cursor.permitsEstimate(at: start + 75))
        sample(&state, 60, 620, source: .index)
        #expect(state.records[target.id]?.meter?.permitsEstimate(at: start + 90) == false)
        #expect(state.review.compactMap { $0.usage?.tokens }.reduce(0,+) == 620)
    }

    @Test @MainActor func persistedGuardRestoresEventsAndOnlyCountsNewUsageAfterRestart() throws {
        let root = try PrivateFiles.directory(URL.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "guard.json")
        let grant = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 300)
        func capture(_ journal: WatchJournal, after offset: Double, total: Int, activity: Activity = .running) throws {
            let event = Observation(target: target, turn: "one", activity: activity, time: grant + offset)
            try journal.update { state in
                let previous = try #require(state.records[target.id]?.status)
                state.records[target.id]?.observe(event)
                state.measure(event, previous: previous, created: grant - 300, queried: true, total: total, source: .index)
            }
        }
        do {
            let journal = try WatchJournal(url: url)
            try journal.update { $0.grant(target, at: grant) }
            try capture(journal, after: 0, total: 800_000)
            try capture(journal, after: 30, total: 800_082)
            try journal.update { $0.pause(target.id) }
        }
        do {
            let journal = try WatchJournal(url: url)
            try capture(journal, after: 140, total: 800_082)
            try capture(journal, after: 160, total: 800_121, activity: .ended)
            try journal.update { $0.pause(target.id) }
        }
        let state = try WatchJournal(url: url).state
        #expect(state.review.compactMap { $0.usage?.tokens }.reduce(0, +) == 121)
        #expect(state.review.compactMap { $0.usage?.seconds }.reduce(0, +) == 50)
        #expect(state.records[target.id]?.meter?.duration == 50)
        let rows = state.review.flatMap { $0.rows(incidentsOnly: true) }
        #expect(rows.map(\.kind) == [.disconnect])
        #expect(rows.first?.event?.reference == state.records[target.id]?.reviewReference)
    }
}

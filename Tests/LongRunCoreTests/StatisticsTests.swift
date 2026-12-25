import Foundation
import Testing
@testable import LongRunCore

struct StatisticsTests {
    let target = Target(environment: .daily, host: "local", account: "a", workspace: "b", thread: "c")
    let start = Date(timeIntervalSince1970: 20_000 * 86400 - 20)

    func sample(
        _ state: inout WatchState, _ seconds: Double, _ tokens: Int?,
        turn: String = "one", activity: Activity = .running, old: Bool = false, queried: Bool = true
    ) {
        let previous = state.records[target.id]?.status ?? .observing
        let event = Observation(target: target, turn: turn, activity: activity, time: start + seconds)
        state.records[target.id]?.observe(event)
        state.measure(
            event, previous: previous, created: old ? start - 1000 : start,
            queried: queried, total: tokens)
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
}

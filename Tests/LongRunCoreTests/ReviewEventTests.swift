import Foundation
import Testing
@testable import LongRunCore

struct ReviewEventTests {
    private let start = Date(timeIntervalSince1970: 20_000 * 86400 + 300)
    private let target = Target(environment: .daily, host: "private-host", account: "private-account",
                                workspace: "private-workspace", thread: "private-thread")

    @Test func onlyRecordTransitionsAndPreserveDailyTotals() throws {
        var state = WatchState()
        state.grant(target, at: start)
        func advance(_ activity: Activity, _ second: Double, _ turn: String = "private-turn") {
            let before = state
            state.records[target.id]?.observe(Observation(target: target, turn: turn, activity: activity, time: start + second))
            state.recordChanges(from: before, at: start + second)
        }
        advance(.running, 1)
        advance(.approval, 2)
        advance(.approval, 3)
        advance(.answer, 4)
        advance(.unknown, 5)
        advance(.running, 6)
        advance(.offline, 7)
        advance(.offline, 8)
        advance(.exhausted(willRetry: false, terminal: true), 9)
        advance(.exhausted(willRetry: false, terminal: true), 10)
        let day = try #require(state.review.first)
        #expect(day.interruptions == 1)
        #expect(day.incidents == 2)
        #expect(day.approvals == 1 && day.answers == 1)
        let rows = day.rows(incidentsOnly: false)
        #expect(rows.map(\.kind) == [.interruption, .disconnect, .unknown, .answer, .approval])
        #expect(rows.map { $0.event?.time } == [9, 7, 5, 4, 2].map { start + Double($0) })
        #expect(day.rows(incidentsOnly: true).map(\.kind) == [.disconnect, .unknown])
        #expect(rows.allSatisfy { $0.event?.main == true && $0.count == 1 })
        #expect(Set(rows.compactMap { $0.event?.reference }).count == 1)
        let encoded = try JSONEncoder().encode(day)
        let string = String(decoding: encoded, as: UTF8.self)
        #expect(!string.contains("private-") && !string.contains(target.id))
        #expect(try JSONDecoder().decode(ReviewDay.self, from: encoded) == day)
        let beforeStop = state
        state.revoke(target)
        state.recordChanges(from: beforeStop, at: start + 20)
        #expect(state.review.first?.rows(incidentsOnly: false) == rows)
        state.recordChanges(from: beforeStop, at: start + 14 * 86400)
        #expect(!state.review.contains { $0.day == day.day })
    }

    @Test func oldCountersAndNewEventsOnSameDayDoNotOverlap() throws {
        var old = ReviewDay(date: start)
        var usage = GuardUsage()
        usage.disconnects = 349
        usage.unknown = 3
        old.usage = usage
        old.unverified = 10
        old.interruptions = 27
        old.approvals = 2
        let data = try JSONEncoder().encode(old)
        #expect(!String(decoding: data, as: UTF8.self).contains("events"))
        var day = try JSONDecoder().decode(ReviewDay.self, from: data)
        #expect(day.rows(incidentsOnly: true).allSatisfy { $0.event == nil })
        #expect(day.rows(incidentsOnly: true).reduce(0) { $0 + $1.count } == 362)
        let before = GuardRecord(target: target, granted: start)
        var after = before
        after.disconnect()
        day.include(before: before, after: after, at: start + 10)
        let rows = day.rows(incidentsOnly: true)
        #expect(rows.count == 4)
        #expect(rows[0].event?.time == start + 10)
        #expect(rows[1].kind == .disconnect && rows[1].event == nil && rows[1].count == 349)
        #expect(rows.reduce(0) { $0 + $1.count } == day.incidents)
        #expect(day.rows(incidentsOnly: false).reduce(0) { $0 + $1.count } == 392)
    }

    @Test func eventLimitPreservesCountsWithoutUnboundedGrowth() throws {
        let before = GuardRecord(target: target, granted: start)
        var after = before
        after.disconnect()
        var day = ReviewDay(date: start)
        for index in 0..<(ReviewDay.eventLimit + 43) {
            day.include(before: before, after: after, at: start + Double(index))
        }
        let rows = day.rows(incidentsOnly: true)
        #expect(rows.count == ReviewDay.eventLimit + 1)
        #expect(rows.last?.count == 43 && rows.last?.event == nil)
        #expect(rows.first?.event?.time == start + Double(ReviewDay.eventLimit + 42))
        #expect(rows.reduce(0) { $0 + $1.count } == day.incidents)
        #expect(try JSONEncoder().encode(day).count < 256 * 1024)
    }

    @Test func closedTabsAndIntentionalHandoffsAreNotOutages() throws {
        let pool = UUID()
        var state = WatchState()
        try state.bind(target, to: pool, at: start)
        state.records[target.id]?.observe(Observation(target: target, turn: "first", activity: .ended, time: start + 1))
        let ended = state
        state.pause(target.id)
        state.recordChanges(from: ended, at: start + 2)
        #expect(state.review.first?.incidents == 0)
        state.records[target.id]?.observe(Observation(target: target, turn: "second", activity: .running, time: start + 3))
        let live = state
        let moved = Target(environment: .daily, host: "new", account: "other", workspace: target.workspace, thread: target.thread)
        try state.switchCodex(pool: pool, accountID: UUID(), account: moved.account, host: moved.host)
        try state.migrateCodexSessions([target.thread: moved], pool: pool)
        state.recordChanges(from: live, at: start + 4)
        #expect(state.review.first?.incidents == 0)
        #expect(state.records[moved.id]?.status == .disconnected)
        #expect(state.records[moved.id]?.reviewReference == live.records[target.id]?.reviewReference)
        state.records[moved.id]?.observe(Observation(target: moved, turn: "third", activity: .running, time: start + 5))
        let connected = state
        state.pause(moved.id)
        state.recordChanges(from: connected, at: start + 6)
        #expect(state.review.first?.incidents == 1)
    }
}

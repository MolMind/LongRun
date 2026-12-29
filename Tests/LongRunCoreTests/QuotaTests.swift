import Foundation
import Testing
import LongRunCore

struct QuotaTests {
    private let pool = UUID()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func read(
        _ value: Double, age: Double = 0, reset: Double = 14400, shared: Bool = false,
        owner: String = "a", allowed: Bool? = true
    ) -> Reading {
        Reading(
            account: owner, checked: now - age,
            windows: [
                .init(id: "s", minutes: 300, remaining: value, reset: now + reset),
                .init(id: "w", minutes: 10080, remaining: 80, reset: now + 96000),
            ], allowed: allowed, shared: shared)
    }

    @Test func emailReplacesOldNicknamesAndFallsBackForKeys() {
        var a = Profile(owner: "a", account: "a", name: "旧名称")
        a.email = "  studio@example.com  "
        #expect(a.displayName == "studio@example.com")
        a.email = " "
        #expect(a.displayName == "旧名称")
        a.source = .apiKey
        a.email = nil
        a.name = "API Key 1"
        #expect(a.displayName == "API Key 1")
    }

    @Test func refreshCadenceAndRetriesAreAccountLocal() {
        var schedule = QuotaRefreshSchedule()
        var a = Profile(owner: "a", account: "a", name: "A")
        var b = Profile(owner: "b", account: "b", name: "B")
        #expect(schedule.nextCheck(for: a, at: now) == now)
        a.history.append(read(75))
        b.history.append(read(20, owner: "b"))
        #expect(schedule.nextCheck(for: a, at: now) == now + 240)
        #expect(schedule.nextCheck(for: b, at: now) == now + 30)
        #expect(schedule.nextCheck(for: a, at: now, waiting: true) == now + 8)
        for remaining in [5.01, 5, 2, 0] {
            a.history.append(read(remaining))
            #expect(schedule.nextCheck(for: a, at: now, guarded: true) == now + (remaining > 5 ? 8 : 1))
            #expect(schedule.nextCheck(for: a, at: now) == now + 30)
        }
        a.history.append(read(50))
        #expect(schedule.nextCheck(for: a, at: now) == now + 90)
        a.history.append(read(80, reset: 15))
        #expect(schedule.nextCheck(for: a, at: now) == now + 15)
        a.readFailed = true
        var time = now
        for delay: TimeInterval in [8, 16, 32, 60, 60] {
            schedule.failed(a.id, at: time)
            #expect(schedule.nextCheck(for: a, at: time) == time + delay)
            #expect(schedule.nextCheck(for: b, at: now) == now + 30)
            time += delay
        }
        schedule.clear(a.id)
        #expect(schedule.nextCheck(for: a, at: time) == time)
        schedule.failed(a.id, at: time)
        #expect(schedule.nextCheck(for: a, at: time) == time + 8)
        a.needsLogin = true
        #expect(schedule.nextCheck(for: a, at: time) == nil)
        a.needsLogin = false
        for source in [Profile.Source.cockpit, .apiKey] {
            a.source = source
            #expect(schedule.nextCheck(for: a, at: time) == nil)
        }
    }

    @Test func displayedReadingsNeverGrantPermission() {
        var a = Profile(owner: "a", account: "a", name: "A", poolID: pool)
        let scope = TaskScope.pool(pool)
        a.history.append(read(60))
        #expect(a.displayedReading(at: now + 301) != nil)
        #expect(a.displayedReading(at: now + 901)?.limiting?.remaining == 60)
        #expect(a.displayedReading(at: now - 1) == nil)
        a.readFailed = true
        #expect(a.displayedReading(at: now)?.limiting?.remaining == 60)
        #expect(a.current(at: now) == nil)
        #expect(scope.remainingPercent(in: [a], at: now) == nil)
        #expect(scope.selection(from: [a], compatible: [a.id], at: now) == nil)
        #expect(scope.availability(in: [a], at: now) == .unknown)
        a.needsLogin = true
        #expect(a.displayedReading(at: now) == nil)
        a.needsLogin = false
        a.history.append(read(50, reset: 30))
        a.readFailed = false
        #expect(a.displayedReading(at: now + 100_000)?.limiting?.remaining == 50)
        #expect(a.current(at: now + 30) == nil)
        #expect(scope.remainingPercent(in: [a], at: now + 30) == nil)
        a.history.append(read(50, owner: "different"))
        #expect(a.displayedReading(at: now) == nil)
    }

    @Test func guardQuotaUsesEachMembersTightestWindow() {
        let scope = TaskScope.pool(pool)
        var a = Profile(owner: "a", account: "a", name: "A", poolID: pool)
        var b = Profile(owner: "b", account: "b", name: "B", poolID: pool)
        let outside = Profile(owner: "c", account: "c", name: "C")
        a.history.append(read(25))
        b.history.append(read(95, owner: "b"))
        #expect(scope.remainingPercent(in: [outside, a, b], at: now) == 52.5)
        #expect(TaskScope.single(b.id).remainingPercent(in: [a, b], at: now) == 80)
        a.history.append(read(0, allowed: false))
        b.history.append(Reading(account: "b", checked: now, windows: [
            .init(id: "short", minutes: 300, remaining: 100, reset: now + 500),
            .init(id: "week", minutes: 10080, remaining: 0, reset: now + 800)
        ], allowed: false))
        #expect(scope.remainingPercent(in: [a, b], at: now) == 0)
        b.history.append(read(20, owner: "b"))
        #expect(scope.remainingPercent(in: [a, b], at: now) == 10)
    }

    @Test func guardQuotaDoesNotGuessWhenReadingsAreMissing() {
        let scope = TaskScope.pool(pool)
        var a = Profile(owner: "a", account: "a", name: "A", poolID: pool)
        #expect(scope.remainingPercent(in: [], at: now) == nil)
        #expect(scope.remainingPercent(in: [a], at: now) == nil)
        a.history.append(read(80, allowed: nil))
        #expect(scope.remainingPercent(in: [a], at: now) == nil)
        a.history.append(read(80))
        #expect(scope.remainingPercent(in: [a], at: now + 301) == nil)
        a.readFailed = true
        #expect(scope.remainingPercent(in: [a], at: now) == nil)
    }

    @Test func poolAveragesOnlyConfirmedReadingsAndRecoversAfterRefresh() {
        let scope = TaskScope.pool(pool)
        var a = Profile(owner: "a", account: "a", name: "A", poolID: pool)
        var b = Profile(owner: "b", account: "b", name: "B", poolID: pool)
        b.history.append(read(60, owner: "b"))
        #expect(scope.remainingPercent(in: [a, b], at: now) == 60)
        for sample in [read(90, age: 301), read(90, reset: 0), read(90, owner: "other"),
                       read(90, allowed: nil), read(90, allowed: false), read(101)] {
            a.history.append(sample)
            let averages = scope.quotaAverages(in: [a, b], at: now)
            #expect(averages.missing == 1)
            #expect(averages.remainingPercent() == 60)
            #expect(averages.remainingPercent(minutes: 300) == 60)
            #expect(averages.nextReset == now + 14400)
        }
        a.history.append(read(20))
        a.readFailed = true
        #expect(scope.remainingPercent(in: [a, b], at: now) == 60)
        a.readFailed = false
        a.needsLogin = true
        #expect(scope.remainingPercent(in: [a, b], at: now) == 60)
        a.needsLogin = false
        a.history.append(read(30, age: -1))
        #expect(scope.remainingPercent(in: [a, b], at: now + 1) == 45)
        #expect(scope.remainingPercent(in: [a, b], at: now + 301) == 30)
        #expect(scope.remainingPercent(in: [a, b], at: now + 302) == nil)
    }

    @Test func windowAveragesUseTheirOwnReadingsAndZeroDoesNotProvePoolExhaustion() {
        let scope = TaskScope.pool(pool)
        var a = Profile(owner: "a", account: "a", name: "A", poolID: pool)
        var b = Profile(owner: "b", account: "b", name: "B", poolID: pool)
        a.history.append(read(0, allowed: false))
        #expect(scope.remainingPercent(in: [a, b], at: now) == 0)
        #expect(scope.availability(in: [a, b], at: now) == .unknown)
        #expect(scope.selection(from: [a, b], compatible: [a.id, b.id], at: now) == nil)
        b.history.append(Reading(account: "b", checked: now, windows: [
            .init(id: "w1", minutes: 10080, remaining: 60, reset: now + 800),
            .init(id: "w2", minutes: 10080, remaining: 40, reset: now + 900)
        ], allowed: true))
        let averages = scope.quotaAverages(in: [a, b], at: now)
        #expect(averages.missing == 0)
        #expect(averages.remainingPercent() == 20)
        #expect(averages.remainingPercent(minutes: 300) == 0)
        #expect(averages.remainingPercent(minutes: 10080) == 60)
        #expect(scope.quotaAverages(in: [b], at: now).remainingPercent(minutes: 300) == nil)
    }

    @Test func p3bTrendsRequireReliableSamples() {
        for (index, previous) in [
            read(22, age: 600), read(22, age: 600, reset: 3600),
            read(18, age: 600), read(22, age: 600, shared: true),
            read(22, age: 600, owner: "someone"), read(22, age: 600, allowed: nil),
        ].enumerated() {
            var h = UsageHistory()
            h.append(previous)
            h.append(read(21, age: 300))
            #expect(h.estimate(at: now) == nil)
            h.append(read(20))
            #expect(h.estimate(at: now) == (index == 0 ? 6000 : nil))
            #expect(h.estimate(at: now + 301) == nil)
        }
        for r in [
            read(0), read(12, age: 301), read(60, reset: -1), read(80, allowed: nil),
            read(90, allowed: false), read(101), read(50, owner: "other"),
        ] {
            #expect(!r.usable(at: now, for: "a"))
        }
    }
    @Test func p5bScopedSelectionAndSafety() {
        var a = Profile(owner: "a", account: "a", name: "A", poolID: pool)
        var b = Profile(owner: "b", account: "b", name: "B", poolID: pool)
        var other = Profile(owner: "c", account: "c", name: "C")
        a.history.append(read(70))
        b.history.append(read(50, reset: 7800, owner: "b"))
        other.history.append(read(80, reset: 10, owner: "c"))
        let compatible: Set<UUID> = [a.id, b.id, other.id]
        func choose(_ scope: TaskScope) -> UUID? {
            scope.selection(from: [other, a, b], compatible: compatible, at: now)?.id
        }
        #expect(choose(.pool(pool)) == b.id)
        #expect(choose(.single(a.id)) == a.id)
        b.history.append(read(20, reset: 300, owner: "b"))
        #expect(choose(.pool(pool)) == a.id)
        a.history.append(read(0))
        #expect(choose(.single(a.id)) == nil)
        #expect(choose(.pool(pool)) == b.id)
        b.needsLogin = true
        #expect(choose(.pool(pool)) == nil)
        for activity in [
            Activity.running, .answer, .resting, .retrying, .approval, .unknown, .activeUnverified, .offline,
        ] {
            #expect(!activity.permitsRestart)
        }
    }
    @Test func rejectUnsafeFileAndLease() throws {
        let folder = try PrivateFiles.directory(URL.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "test")
        try PrivateFiles.store(["item"], at: url)
        let file = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(file[.posixPermissions] as? Int == 0o600)
        let link = folder.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        #expect(throws: StorageError.self) { try PrivateFiles.read([String].self, from: link) }
        #expect(throws: StorageError.self) { try FileLease(link) }
    }
}

extension QuotaTests {
    @Test func p5bScopeExhaustionNeedsFreshProofForEveryMember() {
        var a = Profile(owner: "a", account: "a", name: "A", poolID: pool)
        var b = Profile(owner: "b", account: "b", name: "B", poolID: pool)
        a.history.append(read(0, allowed: false))
        #expect(TaskScope.single(a.id).availability(in: [a, b], at: now) == .exhausted)
        #expect(TaskScope.pool(pool).availability(in: [a, b], at: now) == .unknown)
        b.history.append(read(70, owner: "b"))
        #expect(TaskScope.pool(pool).availability(in: [a, b], at: now) == .available)
        b.history.append(read(0, owner: "b", allowed: false))
        #expect(TaskScope.pool(pool).availability(in: [a, b], at: now) == .exhausted)
        b.readFailed = true
        #expect(TaskScope.pool(pool).availability(in: [a, b], at: now) == .unknown)
    }
}

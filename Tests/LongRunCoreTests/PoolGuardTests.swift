import Foundation
import Testing
@testable import LongRunCore

@MainActor
struct PoolGuardTests {
    @Test func expiredGuardCredentialAllowsOnlyVerifiedFailureHandoff() throws {
        let now = Date()
        let pool = ResourcePool(name: "expired")
        var account = Profile(owner: "owner", account: "account", name: "user", poolID: pool.id)
        account.history.append(Reading(account: account.account, checked: now,
            windows: [.init(id: "window", minutes: 300, remaining: 88, reset: now + 3600)], allowed: true))
        account.needsLogin = true
        account.readFailed = true
        account.guardLoginExpiredAt = now - 2
        let target = Target(environment: .daily, host: "local", account: account.account,
                            workspace: "workspace", thread: "thread")
        var state = WatchState()
        try state.bindCodex(pool: pool.id, environmentID: pool.environmentID, environment: .daily,
                            host: target.host, account: account.account, accountID: account.id, at: now - 20)
        try state.attach(target, to: pool.id, at: now - 20)
        let binding = try #require(state.guards[pool.id])
        let failure = Observation(target: target, turn: "expired-turn", activity: .authorizationFailure,
                                  time: now, input: .clear, completedAt: now - 1)
        state.records[target.id]?.observe(failure)
        #expect(state.canRotate(pool: pool, account: account, host: target.host,
                                observed: [failure], at: now))
        #expect(state.rotationContinuations([failure], binding: binding).map { $0.turn } == ["expired-turn"])
        let other = account
        var ordinary = other
        ordinary.guardLoginExpiredAt = nil
        #expect(!state.canRotate(pool: pool, account: ordinary, host: target.host,
                                 observed: [failure], at: now))
    }

    @Test func historicalLoginErrorCannotTriggerOrAuthorizeItsOwnContinuation() throws {
        let now = Date()
        let pool = ResourcePool(name: "guard")
        var account = Profile(owner: "a", account: "a", name: "user", poolID: pool.id)
        account.history.append(Reading(account: "a", checked: now,
            windows: [.init(id: "s", minutes: 300, remaining: 2, reset: now + 3600)], allowed: true))
        let target = Target(environment: .daily, host: "local", account: "a", workspace: "w", thread: "one")
        var state = WatchState()
        try state.bindCodex(pool: pool.id, environmentID: pool.environmentID, environment: .daily,
                            host: "local", account: "a", accountID: account.id, at: now - 100)
        try state.attach(target, to: pool.id, at: now - 10)
        let binding = try #require(state.guards[pool.id])
        func prior(_ end: Date?, input: Observation.Input = .clear) -> Observation {
            Observation(target: target, turn: "prior", activity: .priorAuthorizationFailure,
                        time: now, input: input, completedAt: end)
        }
        let old = prior(now - 200)
        state.records[target.id]?.observe(old)
        #expect(state.rotationContinuations([old], binding: binding).isEmpty)
        #expect(!state.canRotate(pool: pool, account: account, host: "local", observed: [old], at: now))
        #expect(throws: PoolIssue.self) { try state.claimRotation([old], binding: binding) }
        for event in [prior(nil), prior(now - 50), prior(now - 100), prior(now + 1),
                      prior(now - 200, input: .unavailable), prior(now - 200, input: .editing), prior(now - 200, input: .queued)] {
            var draft = state
            draft.records[target.id]?.observe(event)
            #expect(!draft.canRotate(pool: pool, account: account, host: "local", observed: [event], at: now, manualRecovery: true))
        }
        let failed = Observation(target: target, turn: "quota", activity: .exhausted(willRetry: false, terminal: true), time: now)
        state.records[target.id]?.observe(failed)
        state.records[target.id]?.observe(old)
        #expect(state.records[target.id]?.failure?.turn == "quota")
        #expect(!state.canRotate(pool: pool, account: account, host: "local", observed: [old], at: now, manualRecovery: true))
    }

    @Test func retryOnlyAcknowledgedInterruptsAndNeverReplayAfterRebinding() throws {
        let time = Date()
        let pool = ResourcePool(name: "guard")
        var source = Profile(owner: "a", account: "a", name: "A", poolID: pool.id)
        source.history.append(Reading(account: "a", checked: time,
            windows: [.init(id: "s", minutes: 300, remaining: 2, reset: nil)], allowed: true))
        let target = Target(environment: .daily, host: "host", account: "a", workspace: "project", thread: "1")
        let second = Target(environment: .daily, host: "host", account: "a", workspace: "project", thread: "2")
        var state = WatchState()
        func bind() throws -> CodexGuard {
            try state.bindCodex(pool: pool.id, environmentID: pool.environmentID, environment: .daily,
                                host: target.host, account: target.account, accountID: source.id, at: time)
            try state.attach(target, to: pool.id, at: time)
            try state.attach(second, to: pool.id, at: time)
            return try #require(state.guards[pool.id])
        }
        let binding = try bind()
        let running = Observation(target: target, turn: "old", activity: .running, time: time)
        let stopped = Observation(target: target, turn: "old", activity: .stopped, time: time + 1)
        let failed = Observation(target: second, turn: "limit", activity: .exhausted(willRetry: false, terminal: true), time: time)
        state.records[target.id]?.observe(running)
        state.records[second.id]?.observe(failed)
        #expect(state.disconnectedContinuations(binding, at: time).map(\.turn) == ["limit"])
        try state.acknowledgeRotationInterrupt(running, binding: binding)
        state.pause(target.id)
        state = try JSONDecoder().decode(WatchState.self, from: JSONEncoder().encode(state))
        #expect(Set(state.disconnectedContinuations(binding, at: time).map(\.turn)) == ["old", "limit"])
        state.records[target.id]?.observe(stopped)
        let snapshot = [stopped, failed]
        #expect(state.canRotate(pool: pool, account: source, host: target.host, observed: snapshot, at: time + 1))
        let pending = state.rotationContinuations(snapshot, binding: binding)
        #expect(pending.map(\.activity) == [.running, failed.activity])
        for input in [Observation.Input.queued, .editing] {
            var copy = state
            let changed = Observation(target: target, turn: "old", activity: .stopped, time: time + 2, input: input)
            copy.records[target.id]?.observe(changed)
            #expect(copy.rotationContinuations([changed], binding: binding).isEmpty)
            #expect(!copy.canRotate(pool: pool, account: source, host: target.host, observed: [changed, failed], at: time + 2))
        }
        try state.claimRotation(pending, binding: binding)
        #expect(state.disconnectedContinuations(binding, at: time + 2).isEmpty)
        state.revokeCodex(pool.id)
        let rebound = try bind()
        state.records[target.id]?.observe(stopped)
        state.records[second.id]?.observe(failed)
        #expect(state.rotationContinuations(snapshot, binding: rebound).isEmpty)
        let next = Observation(target: target, turn: "next", activity: .running, time: time + 3)
        state.records[target.id]?.observe(next)
        #expect(state.rotationContinuations([next, failed], binding: rebound).map(\.turn) == ["next"])
        #expect(state.canRotate(pool: pool, account: source, host: target.host, observed: [next, failed], at: time + 3))
        state.pause(second.id)
        try state.confirmUnloaded(in: rebound, loaded: ["1", "2"])
        #expect(!state.canRotate(pool: pool, account: source, host: target.host, observed: [next], at: time + 3))
        try state.confirmUnloaded(in: rebound, loaded: ["1"])
        #expect(state.canRotate(pool: pool, account: source, host: target.host, observed: [next], at: time + 3))
        state.records[second.id]?.observe(Observation(target: second, turn: "approval", activity: .approval, time: time + 4))
        state.pause(second.id)
        #expect(!state.canRotate(pool: pool, account: source, host: target.host, observed: [next], at: time + 4))
    }

    @Test func rotationUsesTwoPercentSafetyMargin() throws {
        let time = Date()
        let pool = ResourcePool(name: "低额度")
        var account = Profile(owner: "a", account: "a", name: "A", poolID: pool.id)
        account.history.append(Reading(account: "a", checked: time,
            windows: [.init(id: "s", minutes: 300, remaining: 2, reset: time + 7200)], allowed: true))
        let target = Target(environment: .isolated(account.id), host: "host", account: "a",
                            workspace: "one", thread: "1")
        var state = WatchState()
        try state.bindCodex(pool: pool.id, environmentID: pool.environmentID, environment: target.environment,
                            host: target.host, account: target.account, accountID: account.id, at: time)
        try state.attach(target, to: pool.id, at: time)
        func canRotate(_ activity: Activity, input: Observation.Input = .unavailable) -> Bool {
            let event = Observation(target: target, turn: "live", activity: activity, time: time, input: input)
            state.records[target.id]?.observe(event)
            return state.canRotate(pool: pool, account: account, host: target.host, observed: [event], at: time)
        }
        #expect(canRotate(.running))
        #expect(!canRotate(.running, input: .queued))
        #expect(!canRotate(.approval))
        #expect(!canRotate(.answer))
        #expect(!canRotate(.stopped))
        let stopped = Observation(target: target, turn: "live", activity: .stopped, time: time)
        #expect(state.canRotate(pool: pool, account: account, host: target.host,
                                observed: [stopped], at: time, manualRecovery: true))
        #expect(!stopped.requiresHandoff)
        for activity in [Activity.approval, .answer, .unknown] {
            let unsafe = Observation(target: target, turn: "live", activity: activity, time: time)
            #expect(!state.canRotate(pool: pool, account: account, host: target.host,
                                     observed: [unsafe], at: time, manualRecovery: true))
        }
        for remaining in [2.01, 1.5, 0, 2] {
            account.history.append(Reading(account: "a", checked: time, windows: [
                .init(id: "s", minutes: 300, remaining: 87, reset: nil),
                .init(id: "w", minutes: 10080, remaining: remaining, reset: nil)], allowed: true))
            #expect(canRotate(.running) == (remaining <= 2))
        }
        let terminal = Observation(target: target, turn: "t1",
                                   activity: .exhausted(willRetry: false, terminal: true), time: time)
        state.records[target.id]?.observe(terminal)
        #expect(state.canRotate(pool: pool, account: account, host: target.host,
                                observed: [terminal], at: time))
    }

    @Test func rotationRequiresFreshActiveAccountExhaustionAndQuiescentSessions() throws {
        let time = Date()
        let pool = ResourcePool(name: "开发")
        var account = Profile(owner: "a", account: "a", name: "A", poolID: pool.id)
        var spare = Profile(owner: "b", account: "b", name: "B", poolID: pool.id)
        account.history.append(Reading(account: "a", checked: time,
            windows: [.init(id: "s", minutes: 300, remaining: 0, reset: time + 7200)], allowed: false))
        spare.history.append(Reading(account: "b", checked: time,
            windows: [.init(id: "s", minutes: 300, remaining: 85, reset: time + 7200)], allowed: true))
        let a = Target(environment: .isolated(account.id), host: "host", account: "a", workspace: "one", thread: "1")
        let b = Target(environment: .isolated(account.id), host: "host", account: "a", workspace: "two", thread: "2")
        var state = WatchState()
        try state.bindCodex(pool: pool.id, environmentID: pool.environmentID, environment: a.environment,
                            host: a.host, account: a.account, accountID: account.id, at: time - 20)
        try state.attach(a, to: pool.id, at: time - 10)
        try state.attach(b, to: pool.id, at: time - 10)
        let limit = Observation(target: a, turn: "t1", activity: .exhausted(willRetry: false, terminal: true), time: time)
        let done = Observation(target: b, turn: "t2", activity: .ended, time: time)
        state.records[a.id]?.observe(limit)
        state.records[b.id]?.observe(done)
        func allowed(_ events: [Observation], host: String = "host") -> Bool {
            state.canRotate(pool: pool, account: account, host: host, observed: events, at: time)
        }
        #expect(TaskScope.pool(pool.id).availability(in: [account, spare], at: time) == .available)
        #expect(allowed([limit, done]))
        #expect(!allowed([limit]))
        state.pause(b.id)
        #expect(allowed([limit]))
        #expect(Set(state.rotationTargets(pool: pool.id, observed: [limit]) ?? []) == [a, b])
        let saved = try JSONEncoder().encode(state)
        state = try JSONDecoder().decode(WatchState.self, from: saved)
        state.pause(b.id)
        #expect(allowed([limit]))
        for activity in [Activity.running, .approval, .answer, .retrying, .resting, .unknown, .activeUnverified] {
            state.records[b.id]?.observe(Observation(target: b, turn: "active", activity: activity, time: time))
            state.pause(b.id)
            #expect(!allowed([limit]), "Disconnected while \(activity)")
        }
        for input in [Observation.Input.queued, .editing] {
            state.records[b.id]?.observe(Observation(target: b, turn: "busy", activity: .ended, time: time, input: input))
            state.pause(b.id)
            #expect(!allowed([limit]))
        }
        state.records[b.id]?.observe(done)
        #expect(!allowed([limit, limit]))

        #expect(!allowed([limit, done], host: "other"))
        #expect(!allowed([Observation(target: a, turn: "new", activity: limit.activity, time: time), done]))
        for activity in [Activity.running, .approval, .answer, .retrying, .resting, .unknown, .activeUnverified] {
            #expect(!allowed([limit, Observation(target: b, turn: "t2", activity: activity, time: time)]))
        }
        for input in [Observation.Input.queued, .editing] {
            #expect(!allowed([Observation(target: a, turn: "t1", activity: limit.activity, time: time, input: input), done]))
        }
        #expect(!state.canRotate(pool: pool, account: account, host: a.host, observed: [limit, done], at: time + 301))
        account.readFailed = true
        #expect(!allowed([limit, done]))
        account.readFailed = false
        account.history.append(Reading(account: "a", checked: time,
            windows: [.init(id: "s", minutes: 300, remaining: 50, reset: time + 7200)], allowed: true))
        #expect(!allowed([limit, done]))
    }

    @Test func onePoolOwnsOneCodexGuardAndCanCarryManySessions() throws {
        var book = Book()
        let pool = try book.create(name: "夜间任务")
        let first = Target(
            environment: .isolated(UUID()), host: "old-host", account: "old-account", workspace: "/work/a",
            thread: "thread-a")
        let second = Target(
            environment: first.environment, host: first.host, account: first.account, workspace: "/work/b",
            thread: "thread-b")
        let journal = try WatchJournal()

        try journal.update { try $0.bindCodex(
            pool: pool.id, environment: first.environment, host: first.host, account: first.account, at: Date()) }
        try journal.update { try $0.attach(first, to: pool.id, at: Date()) }
        try journal.update { try $0.attach(second, to: pool.id, at: Date()) }

        #expect(journal.state.guards.count == 1)
        #expect(journal.state.records.count == 2)
        #expect(journal.state.records.values.allSatisfy { $0.poolID == pool.id })
        #expect(throws: PoolIssue.apiGuardConflict) {
            try journal.update {
                try $0.bindCodex(
                    pool: pool.id, environment: first.environment, host: first.host, account: first.account, at: Date())
            }
        }
    }

    @Test func switchingCodexAccountKeepsPoolAndInvalidatesUnresumableThreads() throws {
        var book = Book()
        let pool = try book.create(name: "开发")
        let oldEnvironment = Target.Environment.isolated(UUID())
        let first = Target(
            environment: oldEnvironment, host: "old-host", account: "old-account", workspace: "/work/a",
            thread: "thread-a")
        let second = Target(
            environment: oldEnvironment, host: "old-host", account: "old-account", workspace: "/work/b",
            thread: "thread-b")
        let journal = try WatchJournal()
        try journal.update {
            try $0.bindCodex(
                pool: pool.id, environmentID: pool.environmentID, environment: first.environment,
                host: first.host, account: first.account, at: Date())
            try $0.attach(first, to: pool.id, at: Date())
        }
        try journal.update { try $0.attach(second, to: pool.id, at: Date()) }

        let newAccount = UUID()
        try journal.update {
            try $0.switchCodex(pool: pool.id, accountID: newAccount, account: "new-account", host: "new-host")
            try $0.migrateCodexSessions(
                ["thread-a": Target(
                    environment: .isolated(newAccount), host: "new-host", account: "new-account", workspace: "/work/a",
                    thread: "thread-a")], pool: pool.id)
        }

        let guardBinding = try #require(journal.state.guards[pool.id])
        #expect(guardBinding.accountID == newAccount)
        #expect(guardBinding.environmentID == pool.environmentID)
        #expect(guardBinding.environment == .isolated(newAccount))
        #expect(guardBinding.host == "new-host")
        #expect(journal.state.records.count == 2)
        #expect(journal.state.records.values.first(where: { $0.target.thread == "thread-a" })?.target.account == "new-account")
        #expect(journal.state.records.values.first(where: { $0.target.thread == "thread-b" })?.status == .changed)
    }
}

extension PoolGuardTests {
    @Test func mainGuardIsExclusiveAndStaysLocalAcrossRotation() throws {
        var state = WatchState()
        let pool = UUID(), next = UUID(), time = Date()
        try state.bindCodex(pool: pool, environment: .daily, host: "first", account: "a", accountID: UUID(), at: time)
        #expect(throws: PoolIssue.apiGuardConflict) {
            try state.bindCodex(pool: UUID(), environment: .daily, host: "other", account: "b", accountID: next, at: time)
        }
        let target = Target(environment: .daily, host: "first", account: "a", workspace: "project", thread: "thread")
        try state.attach(target, to: pool, at: time)
        try state.switchCodex(pool: pool, accountID: next, account: "b", host: "second")
        let replacement = Target(environment: .daily, host: "second", account: "b",
                                 workspace: target.workspace, thread: target.thread)
        try state.migrateCodexSessions([target.thread: replacement], pool: pool)
        #expect(state.guards[pool]?.environment == .daily)
        #expect(state.guards[pool]?.accountID == next)
        #expect(state.records[replacement.id]?.target == replacement)
        #expect(state.records[target.id] == nil)
        state.revokeCodex(pool)
        try state.bindCodex(pool: UUID(), environment: .daily, host: "second", account: "b", accountID: next, at: time)
    }
}

extension PoolGuardTests {
    @Test func monitorSurvivesRestartWithoutControlOrDuplicateResumption() throws {
        let folder = try PrivateFiles.directory(URL.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "guard.json")
        let pool = ResourcePool(name: "main")
        var account = Profile(owner: "a", account: "a", name: "A", poolID: pool.id)
        let now = Date()
        account.history.append(Reading(account: "a", checked: now,
            windows: [.init(id: "s", minutes: 300, remaining: 1, reset: nil)], allowed: true))
        let target = Target(environment: .daily, host: "host", account: "a", workspace: "one", thread: "1")
        let event = Observation(target: target, turn: "turn-1", activity: .running, time: now)
        do {
            let journal = try WatchJournal(url: file)
            try journal.update { state in
                try state.bindCodex(pool: pool.id, environmentID: pool.environmentID, environment: .daily,
                                    host: "host", account: account.account, accountID: account.id, at: now, monitorOnly: true)
            }
            #expect(throws: PoolIssue.self) { try journal.update { try $0.attach(target, to: pool.id, at: now) } }
            #expect(!journal.state.canRotate(pool: pool, account: account, host: "host", observed: [event], at: now))
        }
        do {
            let journal = try WatchJournal(url: file)
            let original = try #require(journal.state.guards[pool.id])
            #expect(original.isMonitor)
            #expect(throws: PoolIssue.self) { try journal.update { try $0.claimRotation([event], binding: original) } }
            try journal.update { state in
                try state.switchCodex(pool: pool.id, accountID: account.id, account: account.account, host: "host", enableControl: true)
                try state.attach(target, to: pool.id, at: now)
                state.records[target.id]?.observe(event)
            }
            let upgraded = try #require(journal.state.guards[pool.id])
            #expect(!upgraded.isMonitor && original.authorization != upgraded.authorization)
            try journal.update { try $0.claimRotation([event], binding: upgraded) }
        }
        let reloaded = try WatchJournal(url: file)
        let binding = try #require(reloaded.state.guards[pool.id])
        #expect(throws: PoolIssue.self) { try reloaded.update { try $0.claimRotation([event], binding: binding) } }
    }
}

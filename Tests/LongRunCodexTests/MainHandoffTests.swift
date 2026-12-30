import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

@MainActor private final class HandoffLink: CodexChannel {
    let thread = UUID().uuidString
    let target = Profile(owner: PrivateFiles.fingerprint("next"), account: PrivateFiles.fingerprint("team"), name: "B")
    var user = "original"
    var turn = "old"
    var active = true
    var flags = [String]()
    var exhausted = false
    var failureStatus = "idle"
    var listedStatus = "notLoaded"
    var failureCode = "usageLimitExceeded"
    var completedAt = 101.0
    var queued = false
    var queueUnavailable = false
    var lostInterruptReply = false
    var rejectFirstJoin = false
    var lostStartReply = false
    var actions = [String]()
    override func request(_ method: String, _ params: JSON = [:], timeout: Int = 18) async throws -> JSON {
        if let id = params["threadId"] as? String { #expect(id == thread) }
        switch method {
        case "account/read":
            if user.isEmpty { return ["account": NSNull()] }
            return ["account": ["type": "chatgpt"], "userId": user, "workspaceRouting": ["chatgptAccountId": "team"]]
        case "thread/loaded/list": return ["data": [thread]]
        case "thread/list", "thread/read":
            let status: JSON = method == "thread/list" ? ["type": listedStatus] :
                ["type": active ? "active" : (exhausted ? failureStatus : "idle"), "activeFlags": flags]
            let row: JSON = ["id": thread, "originator": "Codex Desktop", "source": "appServer",
                             "cwd": "/project", "createdAt": 100.0, "parentThreadId": NSNull(),
                             "attachedToThreadId": NSNull(), "forkedFromId": NSNull(), "ephemeral": false, "status": status]
            return method == "thread/list" ? ["data": [row]] : ["thread": row]
        case "thread/queue/list":
            if queueUnavailable { throw CodexIssue.timeout }
            return ["data": queued ? ["queued"] : []]
        case "thread/turns/list":
            if exhausted {
                let failure: JSON = ["id": turn, "status": "failed", "completedAt": completedAt,
                                     "error": ["codexErrorInfo": failureCode]]
                return ["data": [failure]]
            }
            return ["data": [["id": turn, "status": active ? "inProgress" : "interrupted"]]]
        case "turn/interrupt":
            #expect(params["turnId"] as? String == turn)
            active = false
            if lostInterruptReply { throw CodexIssue.timeout }
        case "thread/resume":
            actions.append(method)
            if rejectFirstJoin { rejectFirstJoin = false; throw CodexIssue.rejected }
            return ["thread": ["id": thread]]
        case "turn/start":
            #expect((params["input"] as? [JSON])?.isEmpty == true)
            #expect(user == "next")
            #expect(!active)
            #expect(params["approvalPolicy"] == nil)
            active = true
            turn = "new"
            actions.append(method)
            if lostStartReply { throw CodexIssue.timeout }
            return ["turn": ["id": turn, "status": "inProgress"]]
        default: throw CodexIssue.incompatible
        }
        actions.append(method)
        return [:]
    }
}

@MainActor private final class MultiThreadLink: CodexChannel {
    let first = HandoffLink(stream: Stdio(configure: Process()), readOnly: false)
    let second = HandoffLink(stream: Stdio(configure: Process()), readOnly: false)

    override func request(_ method: String, _ params: JSON = [:], timeout: Int = 18) async throws -> JSON {
        if method == "thread/loaded/list" { return ["data": [first.thread, second.thread]] }
        if method == "thread/list" {
            var rows = [JSON]()
            for link in [first, second] {
                let result = try await link.request(method, params)
                rows += try #require(result["data"] as? [JSON])
            }
            return ["data": rows]
        }
        let link = params["threadId"] as? String == second.thread ? second : first
        return try await link.request(method, params, timeout: timeout)
    }
}

@MainActor struct MainHandoffTests {
    @Test func priorLoginFailureStaysIdleDuringTwoPercentRotation() async throws {
        let link = MultiThreadLink(stream: Stdio(configure: Process()), readOnly: false)
        defer { link.first.close(); link.second.close(); link.close() }
        let previous = link.second
        previous.turn = "old-login"
        previous.active = false
        previous.exhausted = true
        previous.failureCode = "unauthorized"
        previous.listedStatus = "idle"
        let pool = ResourcePool(name: "guard")
        let now = Date(), grant = now - 20
        var source = Profile(owner: PrivateFiles.fingerprint("original"), account: PrivateFiles.fingerprint("team"),
                             name: "A", poolID: pool.id)
        source.history.append(Reading(account: source.account, checked: now,
            windows: [.init(id: "s", minutes: 300, remaining: 2, reset: now + 3600)], allowed: true))
        let host = PrivateFiles.fingerprint("local", source.owner)
        let snapshot = try await link.observeThreads(source, environment: .daily, host: host, launch: .distantPast,
            receipts: [:], usage: nil, tracked: [], requireIdleQueues: false, guardGranted: grant).map(\.observation)
        let old = try #require(snapshot.first { $0.target.thread == previous.thread })
        #expect(old.activity == .priorAuthorizationFailure && old.input == .clear && !old.requiresHandoff)
        var state = WatchState()
        try state.bindCodex(pool: pool.id, environmentID: pool.environmentID, environment: .daily,
                            host: host, account: source.account, accountID: source.id, at: grant)
        let binding = try #require(state.guards[pool.id])
        for event in snapshot {
            try state.attach(event.target, to: pool.id, at: grant)
            state.records[event.target.id]?.observe(event)
        }
        #expect(state.records[old.target.id]?.status == .ended)
        #expect(!state.phoneControlAvailable(old.target, turn: old.turn, interrupt: false))
        #expect(state.canRotate(pool: pool, account: source, host: host, observed: snapshot, at: now))
        let pending = state.rotationContinuations(snapshot, binding: binding)
        #expect(pending.map(\.target.thread) == [link.first.thread])
        func blocked(_ expected: CodexIssue = .mainChanged) async {
            await #expect(throws: expected) {
                try await link.stopForRotation(snapshot, source: source, validate: {})
            }
            #expect(link.first.active && link.first.actions.isEmpty && previous.actions.isEmpty)
        }
        previous.queued = true
        await blocked()
        previous.queued = false
        previous.queueUnavailable = true
        await blocked(.timeout)
        previous.queueUnavailable = false
        previous.flags = ["waitingOnApproval"]
        await blocked()
        previous.flags = []
        previous.failureCode = "other"
        await blocked()
        previous.failureCode = "unauthorized"
        previous.completedAt += 1
        await blocked()
        previous.completedAt -= 1
        previous.turn = "manual"
        await blocked()
        previous.turn = old.turn
        try await link.stopForRotation(snapshot, source: source, validate: {})
        try await link.verifyMainBeforeClose(rotation: snapshot, source: source)
        try state.claimRotation(pending, binding: binding)
        #expect(state.rotationContinuations(snapshot, binding: binding).isEmpty)
        link.first.user = "next"
        previous.user = "next"
        try await link.resumeMain(pending, to: link.first.target, validate: {})
        #expect(link.first.actions == ["turn/interrupt", "thread/resume", "turn/start"])
        #expect(previous.actions.isEmpty)
    }

    @Test func loginFailureNeedsHistoricalEndLiveIdleAndEmptyQueue() async throws {
        let link = HandoffLink(stream: Stdio(configure: Process()), readOnly: false)
        defer { link.close() }
        link.user = "next"
        link.active = false
        link.exhausted = true
        link.failureCode = "unauthorized"
        let grant = Date(timeIntervalSince1970: 200)
        func current(_ start: Date? = nil) async throws -> Observation {
            let rows = try await link.observeThreads(link.target, environment: .daily, host: "local", launch: .distantPast,
                receipts: [:], usage: nil, tracked: [], requireIdleQueues: false, guardGranted: start)
            return try #require(rows.first?.observation)
        }
        #expect(try await current().activity == .unknown)
        #expect(try await current(grant).activity == .priorAuthorizationFailure)
        for end in [0.0, 200, 201, Date().timeIntervalSince1970 + 60] {
            link.completedAt = end
            #expect(try await current(grant).activity == .unknown)
        }
        link.completedAt = 101
        link.queueUnavailable = true
        #expect(try await current(grant).activity == .unknown)
        link.queueUnavailable = false
        link.queued = true
        #expect(try await current(grant).input == .queued)
        #expect(try await current(grant).activity == .unknown)
        link.queued = false
        link.failureStatus = "systemError"
        #expect(try await current(grant).activity == .unknown)
        link.listedStatus = "idle"
        link.active = true
        link.flags = ["waitingOnApproval"]
        #expect(try await current(grant).activity == .approval)
        link.flags = ["waitingOnUserInput"]
        #expect(try await current(grant).activity == .answer)
        #expect(link.actions.isEmpty)
    }

    @Test func retryOnlyBeforeStartingAndRequireInterruptAcknowledgement() async throws {
        let link = HandoffLink(stream: Stdio(configure: Process()), readOnly: false)
        defer { link.close() }
        link.user = "next"
        let target = Target(environment: .daily, host: "local", account: link.target.account,
                            workspace: PrivateFiles.fingerprint("/project"), thread: link.thread)
        let event = Observation(target: target, turn: link.turn, activity: .running, time: Date())
        link.lostInterruptReply = true
        await #expect(throws: CodexIssue.timeout) {
            try await link.stopForRotation([event], source: link.target,
                acknowledged: { _ in Issue.record("missing interrupt reply") }, validate: {})
        }
        #expect(!link.active)
        link.rejectFirstJoin = true
        link.lostStartReply = true
        await #expect(throws: CodexIssue.mainInterrupted) {
            try await link.resumeMain([event], to: link.target, validate: {})
        }
        #expect(link.actions == ["thread/resume", "thread/resume", "turn/start"])
    }

    @Test func warmRotationRequiresSameWindowCredentialsAndRecentCheck() {
        let time = Date(), pool = UUID()
        let source = Profile(owner: "a", account: "a", name: "A", poolID: pool)
        let spare = Profile(owner: "b", account: "b", name: "B", poolID: pool)
        let endpoint = Endpoint(instance: UUID(), pid: 2, socketID: UUID(), desktop: 1, launched: time)
        let proof = MainRotationPreparation(endpoint: endpoint, sourceID: source.id, destinationID: spare.id,
            revision: "r", checked: time, mode: "auto", sourceDigest: "first", destinationDigest: "second", model: "m")
        func valid(_ seconds: Double, _ original: String = "first", _ next: String = "second",
                   _ current: Endpoint? = nil, _ revision: String = "r") -> Bool {
            proof.matches(from: source, to: spare, endpoint: current ?? endpoint, installation: revision,
                          sourceDigest: original, destinationDigest: next, at: time + seconds)
        }
        #expect(valid(101))
        #expect(!valid(121))
        #expect(!valid(1, "changed"))
        #expect(!valid(1, "first", "changed"))
        #expect(!valid(1, "first", "second", nil, "new"))
        let replaced = Endpoint(instance: UUID(), pid: 3, socketID: UUID(), desktop: 1, launched: time)
        #expect(!valid(1, "first", "second", replaced))
    }

    @Test func terminalQuotaFailureNeedsExactProofAtCloseAndResume() async throws {
        let link = HandoffLink(stream: Stdio(configure: Process()), readOnly: false)
        defer { link.close() }
        link.active = false
        link.exhausted = true
        link.failureStatus = "systemError"
        link.user = "next"
        let source = link.target
        let rows = try await link.observeThreads(source, environment: .daily, host: PrivateFiles.fingerprint("local", source.owner),
            launch: .distantPast, receipts: [:], usage: nil, tracked: [], requireIdleQueues: false)
        let failed = try #require(rows.first?.observation)
        #expect(failed.activity == .exhausted(willRetry: false, terminal: true))
        #expect(try await link.activeMainTurns(guardDiscovery: true).isEmpty)
        try await link.stopForRotation([failed], source: source, beforeInterrupt: { Issue.record("unexpected interrupt") }, validate: {})
        for ordinarySource in [nil, source] {
            await #expect(throws: CodexIssue.mainChanged) {
                try await link.verifyMainBeforeClose(rotation: nil, source: ordinarySource)
            }
        }
        func blocked() async {
            await #expect(throws: CodexIssue.mainChanged) {
                try await link.verifyMainBeforeClose(rotation: [failed], source: source)
            }
        }
        link.queued = true
        await blocked()
        link.queued = false
        link.failureCode = "serverOverloaded"
        await #expect(throws: CodexIssue.mainChanged) { _ = try await link.activeMainTurns(guardDiscovery: true) }
        await blocked()
        link.failureCode = "usageLimitExceeded"
        link.completedAt = 0
        await blocked()
        link.completedAt = 101
        link.turn = "different"
        await blocked()
        link.turn = failed.turn
        link.user = "someoneElse"
        await blocked()
        link.user = "next"
        link.active = true
        link.flags = ["waitingOnApproval"]
        await blocked()
        link.active = false
        link.flags = []
        #expect(link.actions.isEmpty)
        try await link.verifyMainBeforeClose(rotation: [failed], source: source)
        link.failureCode = "other"
        await #expect(throws: CodexIssue.mainInterrupted) {
            try await link.resumeMain([failed], to: source, validate: {})
        }
        #expect(link.actions == ["thread/resume"])
    }

    @Test func twoQuotaFailuresCanRetryReadOnlyChecksAndContinueOnceEach() async throws {
        let link = MultiThreadLink(stream: Stdio(configure: Process()), readOnly: false)
        defer { link.first.close(); link.second.close(); link.close() }
        let source = Profile(owner: PrivateFiles.fingerprint("original"), account: PrivateFiles.fingerprint("team"), name: "A")
        let events = [link.first, link.second].map { thread in
            thread.active = false
            thread.exhausted = true
            thread.failureStatus = "systemError"
            thread.turn = UUID().uuidString
            let target = Target(environment: .daily, host: PrivateFiles.fingerprint("local", source.owner),
                account: source.account, workspace: PrivateFiles.fingerprint("/project"), thread: thread.thread)
            return Observation(target: target, turn: thread.turn, activity: .exhausted(willRetry: false, terminal: true), time: Date())
        }
        try await link.stopForRotation(events, source: source, beforeInterrupt: { Issue.record("unexpected interrupt") }, validate: {})
        link.second.queued = true
        await #expect(throws: CodexIssue.mainChanged) {
            try await link.verifyMainBeforeClose(rotation: events, source: source)
        }
        link.second.queued = false
        await #expect(throws: CodexIssue.mainChanged) {
            try await link.verifyMainBeforeClose(rotation: [events[0]], source: source)
        }
        #expect(link.first.actions.isEmpty && link.second.actions.isEmpty)
        try await link.verifyMainBeforeClose(rotation: events, source: source)
        link.first.user = "next"
        link.second.user = "next"
        try await link.resumeMain(events, to: link.first.target, validate: {})
        for thread in [link.first, link.second] {
            #expect(thread.actions == ["thread/resume", "turn/start"])
        }
    }

    @Test func blockedDestinationThreadCannotStrandOtherClaims() async throws {
        let link = MultiThreadLink(stream: Stdio(configure: Process()), readOnly: false)
        defer { link.first.close(); link.second.close(); link.close() }
        let events = [link.first, link.second].map { thread in
            thread.user = "next"
            thread.active = false
            let target = Target(environment: .daily, host: "local", account: thread.target.account,
                                workspace: PrivateFiles.fingerprint("/project"), thread: thread.thread)
            return Observation(target: target, turn: thread.turn, activity: .running, time: Date())
        }
        link.first.queued = true
        await #expect(throws: CodexIssue.mainInterrupted) {
            try await link.resumeMain(events, to: link.first.target, validate: {})
        }
        #expect(link.first.actions == ["thread/resume"])
        #expect(link.second.actions == ["thread/resume", "turn/start"])
    }

    @Test func staleListingRequiresLiveStatusAndRechecksQueueBeforeInterrupt() async throws {
        let link = HandoffLink(stream: Stdio(configure: Process()), readOnly: false)
        defer { link.close() }
        link.user = "next"
        func current() async throws -> Observation {
            let rows = try await link.observeThreads(link.target, environment: .daily, host: "local",
                launch: .distantPast, receipts: [:], usage: nil, tracked: [], requireIdleQueues: false)
            return try #require(rows.first?.observation)
        }
        let running = try await current()
        #expect(running.activity == .running)
        for (flag, expected) in [("waitingOnApproval", Activity.approval), ("waitingOnUserInput", .answer)] {
            link.flags = [flag]
            #expect(try await current().activity == expected)
            await #expect(throws: CodexIssue.mainChanged) {
                try await link.stopForRotation([running], source: link.target, validate: {})
            }
        }
        link.flags = []
        link.queued = true
        await #expect(throws: CodexIssue.mainChanged) {
            try await link.stopForRotation([running], source: link.target, validate: {})
        }
        link.active = false
        link.exhausted = true
        let failed = try await current()
        #expect(failed.activity == .exhausted(willRetry: false, terminal: true))
        #expect(failed.input == .queued)
        link.queued = false
        link.failureStatus = "systemError"
        await #expect(throws: CodexIssue.mainChanged) {
            try await link.stopForRotation([running], source: link.target, validate: {})
        }
        let refreshed = try await current()
        try await link.stopForRotation([refreshed], source: link.target, validate: {})
        #expect(link.actions.isEmpty)
    }

    @Test func resumesQuotaStoppedObservationAfterColdSwitch() async throws {
        let link = HandoffLink(stream: Stdio(configure: Process()), readOnly: false)
        defer { link.close() }
        link.user = "next"
        link.active = false
        link.exhausted = true
        let target = Target(
            environment: .daily, host: "local", account: PrivateFiles.fingerprint("team"),
            workspace: PrivateFiles.fingerprint("/project"), thread: link.thread)
        let observation = Observation(
            target: target, turn: link.turn, activity: .exhausted(willRetry: false, terminal: true),
            time: Date(), input: .clear)
        try await link.resumeMain([observation], to: link.target, validate: {})
        #expect(link.actions == ["thread/resume", "turn/start"])
    }

    @Test func resumesOnceInSameThread() async throws {
        let link = HandoffLink(stream: Stdio(configure: Process()), readOnly: false)
        defer { link.close() }
        let selected = try await link.activeMainTurns()
        try await link.interruptMain(selected, validate: {})
        link.user = "next"
        try await link.resumeMain(selected, to: link.target, validate: {})
        #expect(link.actions == ["turn/interrupt", "thread/resume", "turn/start"])
        await #expect(throws: CodexIssue.mainChanged) {
            try await link.resumeMain(selected, to: link.target, validate: {})
        }
        #expect(link.actions.count == 3)
    }

    @Test func reopensRegularSwitchWithoutStartingANewTurn() async throws {
        let link = HandoffLink(stream: Stdio(configure: Process()), readOnly: false)
        defer { link.close() }
        let selected = try await link.activeMainTurns()
        link.user = "next"
        link.active = false
        try await link.reopenMain(selected, to: link.target, validate: {})
        #expect(link.actions == ["thread/resume"])
    }

    @Test func blocksQueuedWorkAndWrongIdentity() async throws {
        let link = HandoffLink(stream: Stdio(configure: Process()), readOnly: false)
        defer { link.close() }
        let selected = try await link.activeMainTurns()
        link.queued = true
        await #expect(throws: CodexIssue.mainChanged) {
            try await link.interruptMain(selected, validate: {})
        }
        #expect(link.actions.isEmpty)
        link.queued = false
        try await link.interruptMain(selected, validate: {})
        link.user = "unexpected"
        await #expect(throws: CodexIssue.mainIdentity) {
            try await link.reopenMain(selected, to: link.target, validate: {})
        }
        #expect(link.actions == ["turn/interrupt"])
    }

    @Test func signedOutDestinationNeverTriggersLoginOrContinuation() async throws {
        let link = HandoffLink(stream: Stdio(configure: Process()), readOnly: false)
        defer { link.close() }
        let selected = try await link.activeMainTurns()
        try await link.interruptMain(selected, validate: {})
        link.user = ""
        await #expect(throws: CodexIssue.mainIdentity) {
            try await link.resumeMain(selected, to: link.target, validate: {})
        }
        #expect(link.actions == ["turn/interrupt"])
    }
}

extension MainHandoffTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    func officialLocalInterruptAndContinue() async throws {
        try await FakeProvider.withThread { service, _, owner, monitor, id in
            service.failFirst = false
            service.hold = 1
            defer { service.hold = nil }
            let input: JSON = ["threadId": id, "input": [["type": "text", "text": "local test"]]]
            let result = try await owner.request("turn/start", input)
            let turn = try #require((result["turn"] as? JSON)?["id"] as? String)
            for _ in 0..<100 where service.posts == 0 { try await Task.sleep(for: .milliseconds(30)) }
            let query: JSON = ["threadId": id, "itemsView": "notLoaded", "limit": 1, "sortDirection": "desc", "deferImages": true]
            let active = try await monitor.request("thread/turns/list", query)
            #expect((active["data"] as? [JSON])?.first?["id"] as? String == turn)
            #expect((active["data"] as? [JSON])?.first?["status"] as? String == "inProgress")
            let queue = try await monitor.request("thread/queue/list", ["threadId": id, "limit": 1])
            #expect((queue["data"] as? [Any])?.isEmpty == true)
            _ = try await monitor.request("turn/interrupt", ["threadId": id, "turnId": turn])
            service.hold = nil
            let stopped = try await monitor.request("thread/turns/list", query)
            #expect((stopped["data"] as? [JSON])?.first?["status"] as? String == "interrupted")
            let resumed = try await monitor.request("thread/resume", ["threadId": id, "excludeTurns": true])
            #expect((resumed["thread"] as? JSON)?["id"] as? String == id)
            let next = try await monitor.request("turn/start", input)
            let nextID = try #require((next["turn"] as? JSON)?["id"] as? String)
            #expect(nextID != turn)
            for _ in 0..<100 where service.posts < 2 { try await Task.sleep(for: .milliseconds(30)) }
            #expect(service.posts == 2)
        }
    }
}

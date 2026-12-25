import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

/// Two real clients of a temporary, signed-out Codex server. No desktop launch.
/// Only this test controls both input paths. A native desktop has neither this
/// generation counter nor a way to attest that the editor is empty.
@MainActor private final class SharedFixture: GuardProvider {
    let user: CodexConnection
    private(set) var observer: CodexConnection
    let target: Target
    let began = Date()
    let controlled: Bool
    var clock: Date
    var duringQuota: (@MainActor () async throws -> Void)?
    var beforeSubmission: (@MainActor () async throws -> Void)?
    private var generation = UUID()
    private(set) var submitted: UUID?
    private(set) var reads = 0
    private(set) var attempts = 0
    private(set) var manualMarker: UUID?

    init(user: CodexConnection, observer: CodexConnection, id: String, controlled: Bool) throws {
        guard user !== observer, user.profile.test, observer.profile.test,
            user.endpoint == observer.endpoint, user.profile.id == observer.profile.id,
            user.profile.store == "file", UUID(uuidString: id) != nil
        else { throw CodexIssue.isolated }
        self.user = user
        self.observer = observer
        self.controlled = controlled
        target = Target(
            environment: .isolated(user.profile.id), host: user.endpoint.instance.uuidString, account: "fixture",
            workspace: user.profile.work.path, thread: id)
        clock = began + 5
    }

    private func input(_ token: UUID, _ text: String) -> JSON {
        [
            "threadId": target.thread, "clientUserMessageId": token.uuidString,
            "input": [["type": "text", "text": text, "text_elements": [String]()] as JSON],
        ]
    }

    func current(_ target: Target) async throws -> Observation {
        guard target == self.target, try Endpoint.current(observer.profile) == observer.endpoint else {
            throw CodexIssue.ownership
        }
        let revision = generation
        let response = try await observer.request("thread/read", ["threadId": target.thread, "includeTurns": false])
        let history = try await observer.request(
            "thread/turns/list",
            ["threadId": target.thread, "limit": 1, "itemsView": submitted == nil ? "notLoaded" : "full"])
        let queue = try await observer.request("thread/queue/list", ["threadId": target.thread, "limit": 1])
        guard let thread = response["thread"] as? JSON, thread["id"] as? String == target.thread,
            thread["modelProvider"] as? String == "fixture", let path = thread["cwd"] as? String,
            URL(fileURLWithPath: path).resolvingSymlinksInPath() == user.profile.work.resolvingSymlinksInPath(),
            let state = thread["status"] as? JSON, state["type"] as? String != "notLoaded",
            let turn = (history["data"] as? [JSON])?.first, let id = turn["id"] as? String,
            let queued = queue["data"] as? [JSON], !controlled || revision == generation
        else { throw CodexIssue.ownership }
        let input: Observation.Input = queued.isEmpty ? (controlled ? .clear : .unavailable) : .queued
        return Observation(
            target: target, turn: id, activity: ThreadDecoder.activity(state, turn: turn),
            time: clock, input: input, settings: "fixture", revision: controlled ? revision.uuidString : nil,
            receipt: submitted.flatMap { ThreadDecoder.receipt(turn, matching: $0) },
            completedAt: (turn["completedAt"] as? TimeInterval).map(Date.init(timeIntervalSince1970:)))
    }

    func quota(_ target: Target) async throws -> Reading {
        reads += 1
        let callback = duringQuota
        duringQuota = nil
        try await callback?()
        let limited = clock < began + 7200
        return Reading(
            account: target.account, checked: clock,
            windows: [
                .init(
                    id: "5h", minutes: 300, remaining: limited ? 0 : 90, reset: limited ? began + 7200 : clock + 7200),
                .init(id: "week", minutes: 10080, remaining: 70, reset: clock + 86400),
            ], allowed: !limited)
    }

    func startIfUnchanged(_ action: Continuation) async throws {
        attempts += 1
        let latest = try await current(action.target)
        let callback = beforeSubmission
        beforeSubmission = nil
        try await callback?()
        // No suspension point between checking and reserving the fixture generation.
        // This only protects writers that enter the same test coordinator.
        guard controlled, action.target == target, latest.turn == action.failedTurn,
            latest.revision == action.revision, latest.settings == action.settings, latest.input == .clear,
            latest.activity == .exhausted(willRetry: false, terminal: true), submitted == nil,
            action.revision == generation.uuidString
        else { throw CodexIssue.ownership }
        submitted = action.id
        generation = UUID()
        let response = try await observer.request("turn/start", input(action.id, action.text))
        let id = try #require((response["turn"] as? JSON)?["id"] as? String)
        try await waitFor(id, activity: .ended)
    }

    func failFirstTurn() async throws -> String {
        guard try await user.isSignedOut(), try await observer.isSignedOut() else { throw CodexIssue.isolated }
        let response = try await user.request("turn/start", input(UUID(), "test limit"))
        let id = try #require((response["turn"] as? JSON)?["id"] as? String)
        try await waitFor(id, activity: .exhausted(willRetry: false, terminal: true))
        return id
    }

    func manual(hold: Bool = false) async throws {
        let token = UUID()
        manualMarker = token
        generation = UUID()
        let response = try await user.request("turn/start", input(token, "test manual continuation"))
        let id = try #require((response["turn"] as? JSON)?["id"] as? String)
        try await waitFor(id, activity: hold ? .activeUnverified : .ended)
    }

    func reconnectAfterManualTurn() async throws {
        observer.close()
        let token = UUID()
        manualMarker = token
        generation = UUID()
        let response = try await user.request("turn/start", input(token, "test manual while disconnected"))
        let id = try #require((response["turn"] as? JSON)?["id"] as? String)
        observer = try CodexConnection(user.profile, endpoint: user.endpoint)
        try await observer.connect()
        guard try await observer.isSignedOut() else { throw CodexIssue.ownership }
        try await waitFor(id, activity: .ended)
    }

    func enqueue() async throws {
        let token = UUID()
        manualMarker = token
        generation = UUID()
        _ = try await user.request("thread/queue/add", input(token, "test queued input"))
    }

    func queuedMarkers() async throws -> [UUID] {
        let response = try await user.request("thread/queue/list", ["threadId": target.thread, "limit": 5])
        let rows = try #require(response["data"] as? [JSON])
        return try rows.map { row in
            let marker = try #require(row["clientUserMessageId"] as? String)
            return try #require(UUID(uuidString: marker))
        }
    }

    func verifyHistory(_ count: Int, newestFirst markers: [UUID]) async throws {
        let history = try await user.request(
            "thread/turns/list", ["threadId": target.thread, "limit": 5, "itemsView": "full"])
        let turns = try #require(history["data"] as? [JSON])
        try #require(turns.count == count && count >= markers.count)
        for (turn, marker) in zip(turns, markers) {
            #expect(ThreadDecoder.receipt(turn, matching: marker) == marker)
            let items = try #require(turn["items"] as? [JSON])
            #expect(items.filter { $0["type"] as? String == "userMessage" }.count == 1)
        }
        let queued = try await queuedMarkers()
        #expect(queued.isEmpty)
    }

    func waitFor(_ id: String, activity: Activity) async throws {
        for _ in 0..<150 {
            let sample = try await current(target)
            if sample.turn == id && sample.activity == activity { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw CodexIssue.timeout
    }
}

@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
struct SharedGuardTests {
    enum Scenario: CaseIterable {
        case manualFinished, manualRunning, manualDuringCheck, manualAtCommit, manualDuringDisconnect
        case queued, missingEditorState, automatic
    }

    private func withWaitingTarget(
        controlled: Bool, reopen: Bool = false,
        run: @MainActor (FakeProvider, SharedFixture, GuardLoop, WatchJournal) async throws -> Void
    ) async throws {
        try await FakeProvider.withThread { service, _, user, observer, thread in
            let host = try SharedFixture(user: user, observer: observer, id: thread, controlled: controlled)
            defer {
                service.hold = nil
                if host.observer !== observer { host.observer.close() }
            }
            let target = host.target
            let file = user.profile.folder.appending(path: "guard-test.json")
            let failure = try await host.failFirstTurn()
            do {
                let journal = try WatchJournal(url: file)
                try journal.update { $0.grant(target, at: host.began) }
                let loop = GuardLoop(journal: journal)
                try await loop.check(target, with: host) { host.clock }
                try #require(journal.state.records[target.id]?.failure?.turn == failure)
                try #require(journal.state.records[target.id]?.status == .waiting(host.began + 7200))
                try #require(service.posts == 1 && host.submitted == nil)
                if !reopen { return try await run(service, host, loop, journal) }
            }
            // Reload persisted state after an unobserved manual submission.
            try await host.reconnectAfterManualTurn()
            let restored = try WatchJournal(url: file)
            try #require(restored.state.records[target.id]?.status == .disconnected)
            try #require(restored.state.records[target.id]?.failure?.turn == failure)
            try await run(service, host, GuardLoop(journal: restored), restored)
        }
    }

    @Test func conditionedRequestsDoNotContinueFailedTurn() async throws {
        try await withWaitingTarget(controlled: false) { service, host, _, journal in
            let failed = try #require(journal.state.records[host.target.id]?.failure?.turn)
            let thread = host.target.thread
            await #expect(throws: CodexIssue.rejected) {
                _ = try await host.observer.request(
                    "turn/steer",
                    [
                        "threadId": thread, "expectedTurnId": failed,
                        "input": [["type": "text", "text": "local test", "text_elements": [String]()] as JSON],
                    ])
            }
            #expect(service.posts == 1)
            let sample = try await host.observer.request(
                "thread/sample", ["threadId": thread, "expectedTurnId": failed, "prompt": "local sample"])
            #expect(sample["sourceTurnId"] as? String == failed)
            #expect(service.posts == 2)
            let unchanged = try await host.current(host.target)
            #expect(unchanged.turn == failed)
            #expect(unchanged.activity == .exhausted(willRetry: false, terminal: true))
            try await host.verifyHistory(1, newestFirst: [])
            try await host.manual()
            await #expect(throws: CodexIssue.rejected) {
                _ = try await host.observer.request(
                    "thread/sample", ["threadId": thread, "expectedTurnId": failed, "prompt": "stale sample"])
            }
            #expect(service.posts == 3)
            try await host.verifyHistory(2, newestFirst: [#require(host.manualMarker)])
        }
    }

    // Negative control. These fields record ancestry, not an atomic condition.
    // Deliberately issue a stale request only against the synthetic conversation.
    @Test func parentTurnIDDoesNotPreventAStaleStart() async throws {
        try await withWaitingTarget(controlled: false) { service, host, _, journal in
            let failed = try #require(journal.state.records[host.target.id]?.failure?.turn)
            try await host.manual()
            let manual = try #require(host.manualMarker)
            let previous = try await host.current(host.target)
            try #require(previous.turn != failed && previous.activity == .ended)
            let late = UUID()
            let response = try await host.observer.request(
                "turn/start",
                [
                    "threadId": host.target.thread, "clientUserMessageId": late.uuidString,
                    "parentTurnId": failed, "rootTurnId": failed,
                    "input": [["type": "text", "text": "local stale control", "text_elements": [String]()] as JSON],
                ])
            let id = try #require((response["turn"] as? JSON)?["id"] as? String)
            #expect(id != previous.turn && id != failed)
            try await host.waitFor(id, activity: .ended)
            #expect(service.posts == 3)
            try await host.verifyHistory(3, newestFirst: [late, manual])
        }
    }

    @Test func preservesManualTurnAndItsQueue() async throws {
        try await withWaitingTarget(controlled: false) { service, host, loop, journal in
            service.hold = 2
            try await host.manual(hold: true)
            let manual = try #require(host.manualMarker)
            let active = try await host.current(host.target)
            try await host.enqueue()
            let queued = try #require(host.manualMarker)
            let before = try await host.queuedMarkers()
            try #require(before == [queued])
            host.clock += 7200
            for _ in 0..<2 { try await loop.check(host.target, with: host) { host.clock } }
            let during = try await host.current(host.target)
            #expect(during.input == .queued)
            #expect(during.turn == active.turn)
            #expect(during.activity == .activeUnverified)
            let after = try await host.queuedMarkers()
            #expect(after == before)
            #expect(journal.state.records[host.target.id]?.failure == nil)
            service.hold = nil
            for _ in 0..<150 {
                let latest = try await host.current(host.target)
                if latest.turn != active.turn && latest.activity == .ended { break }
                try await Task.sleep(for: .milliseconds(40))
            }
            try await loop.check(host.target, with: host) { host.clock }
            #expect(journal.state.records[host.target.id]?.status == .ended)
            #expect(host.attempts == 0)
            #expect(service.posts == 3)
            try await host.verifyHistory(3, newestFirst: [queued, manual])
        }
    }

    @Test func otherThreadKeepsRunning() async throws {
        try await withWaitingTarget(controlled: true) { service, guarded, loop, journal in
            let user = guarded.user
            let target = guarded.target
            let response = try await user.request(
                "thread/start",
                [
                    "cwd": user.profile.work.path, "sandbox": "read-only", "approvalPolicy": "on-request",
                    "threadSource": "fixture", "modelProvider": "fixture", "model": "longrun-local",
                ])
            try #require(response["modelProvider"] as? String == "fixture")
            let otherID = try #require((response["thread"] as? JSON)?["id"] as? String)
            try #require(target.thread != otherID)
            let other = try SharedFixture(user: user, observer: guarded.observer, id: otherID, controlled: false)
            service.hold = 2
            try await other.manual(hold: true)
            for _ in 0..<150 where service.posts < 2 { try await Task.sleep(for: .milliseconds(25)) }
            try #require(service.posts == 2)
            let before = try await other.current(other.target)
            try #require(before.activity == .activeUnverified)

            guarded.clock += 7200
            for _ in 0..<2 { try await loop.check(target, with: guarded) { guarded.clock } }
            #expect(guarded.attempts == 1)
            #expect(journal.state.records[target.id]?.lastConfirmed != nil)
            #expect(journal.state.records[other.target.id] == nil)
            let after = try await other.current(other.target)
            #expect(after.turn == before.turn)
            #expect(after.activity == .activeUnverified)
            #expect(after.input == .unavailable)
            service.hold = nil
            try await other.waitFor(before.turn, activity: .ended)

            try await guarded.verifyHistory(2, newestFirst: [#require(guarded.submitted)])
            try await other.verifyHistory(1, newestFirst: [#require(other.manualMarker)])
            #expect(service.posts == 3)
        }
    }

    @Test(arguments: Scenario.allCases)
    func recovery(_ scenario: Scenario) async throws {
        // Ordinary handovers use only the server's observable state. The control
        // cases additionally model a cooperative writer with a known empty editor.
        let controlled = scenario == .automatic || scenario == .manualAtCommit
        try await withWaitingTarget(controlled: controlled, reopen: scenario == .manualDuringDisconnect) {
            service, host, loop, journal in
            let target = host.target
            host.clock += 7200
            switch scenario {
            case .manualFinished: try await host.manual()
            case .manualRunning:
                service.hold = 2
                try await host.manual(hold: true)
            case .manualDuringCheck: host.duringQuota = { [unowned host] in try await host.manual() }
            case .manualAtCommit: host.beforeSubmission = { [unowned host] in try await host.manual() }
            case .queued:
                // This server may drain a user's queued input immediately upon receipt.
                // Hold the resulting response so the next observation is deterministic.
                service.hold = 2
                try await host.enqueue()
                for _ in 0..<150 where service.posts < 2 { try await Task.sleep(for: .milliseconds(25)) }
                try #require(service.posts == 2)
            case .automatic, .missingEditorState, .manualDuringDisconnect: break
            }
            if scenario == .manualAtCommit {
                await #expect(throws: CodexIssue.ownership) {
                    try await loop.check(target, with: host) { host.clock }
                }
                #expect(host.attempts == 1)
                #expect(journal.state.records[target.id]?.status == .uncertain)
            } else {
                try await loop.check(target, with: host) { host.clock }
                #expect(host.attempts == (scenario == .automatic ? 1 : 0))
            }
            if scenario == .manualRunning || scenario == .queued {
                let active = try await host.current(target)
                #expect(active.activity == .activeUnverified)
                #expect(journal.state.records[target.id]?.failure == nil)
                service.hold = nil
                try await host.waitFor(active.turn, activity: .ended)
            }
            for _ in 0..<2 {
                host.clock += 1
                try await loop.check(target, with: host) { host.clock }
            }
            let record = try #require(journal.state.records[target.id])
            #expect((host.submitted != nil) == (scenario == .automatic))
            #expect((record.lastConfirmed != nil) == (scenario == .automatic))
            if scenario == .missingEditorState {
                try await host.verifyHistory(1, newestFirst: [])
                #expect(service.posts == 1)
                #expect(record.status == .missingProof)
            } else {
                #expect(service.posts == 2)
                let marker = try #require(scenario == .automatic ? host.submitted : host.manualMarker)
                try await host.verifyHistory(2, newestFirst: [marker])
                if scenario != .manualAtCommit { #expect(record.failure == nil) }
            }
            if scenario == .manualDuringCheck { #expect(host.reads == 2) }
            if [.manualFinished, .manualRunning, .manualDuringDisconnect, .queued].contains(scenario) {
                #expect(host.reads == 1)
            }
            if scenario == .manualAtCommit {
                #expect(host.attempts == 1)
                #expect(record.status == .uncertain)
            }
        }
    }
}

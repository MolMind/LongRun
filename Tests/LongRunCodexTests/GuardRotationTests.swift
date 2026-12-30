import Foundation
import Testing
import LongRunCore
@testable import LongRunCodex

/// Only login identities and the desktop origin are simulated. Thread state,
/// queue, interrupt, persistence, resume and turn/start use the installed server.
@MainActor private final class RotationLink: CodexChannel {
    let live: CodexConnection
    let user: String
    init(_ live: CodexConnection, user: String) {
        self.live = live
        self.user = user
        super.init(stream: Stdio(configure: Process()), readOnly: false)
    }

    override func request(_ method: String, _ params: JSON = [:], timeout: Int = 18) async throws -> JSON {
        if method == "account/read" {
            return ["userId": user, "workspaceRouting": ["chatgptAccountId": user], "account": ["type": "chatgpt"]]
        }
        var reply = try await live.request(method, params, timeout: timeout)
        if method == "thread/read", var row = reply["thread"] as? JSON {
            row["originator"] = "Codex Desktop"
            reply["thread"] = row
        }
        if method == "thread/list", let rows = reply["data"] as? [JSON] {
            reply["data"] = rows.map { row in
                var listed = row
                listed["originator"] = "Codex Desktop"
                if user == "A" { listed["status"] = ["type": "notLoaded"] }
                return listed
            }
        }
        return reply
    }
}

@MainActor struct GuardRotationTests {
    enum Window: CaseIterable, Sendable { case main, mainQuota, legacy, stable }

    @Test(.serialized, .enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"), arguments: Window.allCases)
    func liveRotation(window: Window) async throws {
        let exhausted = window == .mainQuota
        let main = window == .main || exhausted
        let pool = ResourcePool(name: "test")
        var original: Backend?
        try await FakeProvider.withThread(guardIndex: pool.environmentID, stableInstance: window == .stable, onBackend: { original = $0 }) { service, env, owner, monitor, id in
            let other = try ProfileHome(id: UUID(), testingIn: env.folder.deletingLastPathComponent().deletingLastPathComponent())
            try FileManager.default.copyItem(at: env.home.appending(path: "config.toml"), to: other.home.appending(path: "config.toml"))
            func profile(_ home: ProfileHome, _ user: String, _ quota: Double) -> Profile {
                let key = PrivateFiles.fingerprint(user)
                var p = Profile(id: home.id, owner: key, account: key, name: user, poolID: pool.id)
                p.history.append(Reading(account: key, checked: Date(), windows: [
                    .init(id: "weekly", minutes: 10080, remaining: quota, reset: nil)], allowed: true))
                return p
            }
            let a = profile(env, "A", exhausted ? 0 : 2)
            let b = profile(other, "B", 85)
            let environment: Target.Environment = main ? .daily : .isolated(env.id)
            let source = RotationLink(monitor, user: "A")
            defer { source.close() }
            service.failFirst = exhausted
            service.hold = exhausted ? nil : 1
            var failed = false
            owner.observeEvidence = {
                if case .terminal(_, _, "failed", true) = $0 { failed = true }
            }
            defer { service.hold = nil }
            let result = try await owner.request("turn/start", ["threadId": id, "input": [["type":"text","text":"test"]]])
            let turn = try #require((result["turn"] as? JSON)?["id"] as? String)
            for _ in 0..<200 where service.posts == 0 || (exhausted && !failed) {
                try await Task.sleep(for: .milliseconds(30))
            }
            let host = main ? PrivateFiles.fingerprint("local", a.owner) : "host"
            let events = try await source.observeThreads(a, environment: environment, host: host, launch: .distantPast,
                receipts: [:], usage: nil, tracked: [], requireIdleQueues: false).map(\.observation)
            let event = try #require(events.first)
            let expected: Activity = exhausted ? .exhausted(willRetry: false, terminal: true) : .running
            try #require(event.turn == turn && event.activity == expected)
            var state = WatchState()
            try state.bindCodex(pool: pool.id, environmentID: pool.environmentID, environment: environment,
                                host: host, account: a.account, accountID: a.id, at: Date())
            try state.attach(event.target, to: pool.id, at: Date())
            state.records[event.target.id]?.observe(event)
            try #require(state.canRotate(pool: pool, account: a, host: host, observed: events, at: Date()))
            let probe = try await Backend(other, installation: Installation.checked(), standby: true, guardIndex: pool.environmentID)
            do {
                let reader = try CodexConnection(standby: probe)
                defer { reader.close() }
                try await reader.connect()
                let response = try await reader.request("thread/read", ["threadId": id, "includeTurns": false])
                try #require((response["thread"] as? JSON)?["id"] as? String == id)
            } catch { await probe.stop(); throw error }
            await probe.stop()
            var interrupted = false
            let binding = try #require(state.guards[pool.id])
            try await source.stopForRotation(events, source: a, beforeInterrupt: { interrupted = true },
                acknowledged: { try state.acknowledgeRotationInterrupt($0, binding: binding) }, validate: {})
            #expect(interrupted == !exhausted)
            var latest = events
            if window == .main {
                // Recreate the controller after the server stopped the original
                // turn, before any account mutation or continuation.
                state = try JSONDecoder().decode(WatchState.self, from: JSONEncoder().encode(state))
                latest = try await source.observeThreads(a, environment: environment, host: host, launch: .distantPast,
                    receipts: [:], usage: nil, tracked: [], requireIdleQueues: false).map(\.observation)
                let stopped = try #require(latest.first)
                try #require(stopped.turn == event.turn && stopped.activity == .stopped)
                state.records[stopped.target.id]?.observe(stopped)
                try #require(state.canRotate(pool: pool, account: a, host: host, observed: latest, at: Date()))
                try await source.stopForRotation(latest, source: a, beforeInterrupt: {
                    Issue.record("interrupted the same turn twice")
                }, validate: {})
            }
            if main { try await source.verifyMainBeforeClose(rotation: latest, source: a) }
            let pending = state.rotationContinuations(latest, binding: binding)
            try #require(pending.map(\.turn) == [event.turn])
            try state.claimRotation(pending, binding: binding)
            #expect(state.rotationContinuations(latest, binding: binding).isEmpty)
            service.hold = nil
            if window != .legacy {
                let first = try #require(original)
                owner.close()
                monitor.close()
                await first.stop()
                try #require(!first.running)
            }
            let runtime = try window == .stable ? ProfileHome(instance: pool.environmentID, account: other) : other
            if window == .stable {
                #expect(runtime.home == env.home && runtime.window == env.window)
                #expect(runtime.lock != env.lock && runtime.instanceLock == env.instanceLock)
            }
            let backend = try await Backend(runtime, installation: Installation.checked(), guardIndex: pool.environmentID)
            do {
                try await backend.ready()
                let link = try CodexConnection(runtime, endpoint: backend.endpoint)
                defer { link.close() }
                try await link.connect()
                try #require(try await link.isSignedOut())
                let dest = RotationLink(link, user: "B")
                defer { dest.close() }
                if main { try await dest.resumeMain(pending, to: b, validate: {}) }
                else { try await dest.resumeGuard(pending, to: b, validate: {}) }
                for _ in 0..<100 where service.posts < 2 { try await Task.sleep(for: .milliseconds(30)) }
                #expect(service.posts == 2)
                let page = try await link.request("thread/turns/list", ["threadId": id, "limit": 2, "sortDirection": "desc", "itemsView": "full"])
                let rows = try #require(page["data"] as? [JSON])
                try #require(rows.count == 2)
                #expect(rows[1]["id"] as? String == turn)
                #expect(rows[1]["status"] as? String == (exhausted ? "failed" : "interrupted"))
                #expect(rows[0]["id"] as? String != turn)
                let items = try #require(rows[0]["items"] as? [JSON])
                #expect(!items.contains { $0["type"] as? String == "userMessage" })
            } catch { await backend.stop(); throw error }
            await backend.stop()
        }
    }
}

import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

/// These probes only write to the synthetic thread created by FakeProvider.withThread.
/// There is no session ID, URL, home directory or prompt supplied by the caller.
@MainActor struct ExistingThreadTests {
    private func start(_ link: CodexConnection, id: String, marker: UUID) async throws -> String {
        guard link.profile.test, link.profile.store == "file", try await link.isSignedOut() else {
            throw CodexIssue.ownership
        }
        let response = try await link.request(
            "turn/start",
            [
                "threadId": id, "clientUserMessageId": marker.uuidString,
                "input": [["type": "text", "text": "local control", "text_elements": [String]()] as JSON],
            ])
        return try #require((response["turn"] as? JSON)?["id"] as? String)
    }

    private func read(_ channel: CodexChannel, id: String) async throws -> (JSON, JSON) {
        let info = try await channel.request("thread/read", ["threadId": id, "includeTurns": false])
        let thread = try #require(info["thread"] as? JSON)
        guard thread["id"] as? String == id, thread["modelProvider"] as? String == "fixture" else {
            throw CodexIssue.ownership
        }
        let history = try await channel.request(
            "thread/turns/list", ["threadId": id, "limit": 1, "itemsView": "notLoaded", "deferImages": true])
        let turn = try #require((history["data"] as? [JSON])?.first)
        #expect((turn["items"] as? [Any])?.isEmpty == true)
        return (thread, turn)
    }

    private func waitFor(_ link: CodexConnection, id: String, turn: String, status: String) async throws -> Activity {
        for _ in 0..<150 {
            let (thread, latest) = try await read(link, id: id)
            if latest["id"] as? String == turn, latest["status"] as? String == status,
                let state = thread["status"] as? JSON, state["type"] as? String != "active"
            {
                return ThreadDecoder.activity(state, turn: latest)
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw CodexIssue.timeout
    }

    private func exhaust(_ owner: CodexConnection, _ observer: CodexConnection, id: String) async throws -> String {
        let failed = try await start(owner, id: id, marker: UUID())
        let limit = try await waitFor(observer, id: id, turn: failed, status: "failed")
        try #require(limit == .exhausted(willRetry: false, terminal: true))
        return failed
    }

    private func beginManualTurn(
        _ owner: CodexConnection, id: String, provider: FakeProvider, marker: UUID = UUID()
    ) async throws -> String {
        provider.hold = 2
        let active = try await start(owner, id: id, marker: marker)
        for _ in 0..<150 where provider.posts < 2 { try await Task.sleep(for: .milliseconds(25)) }
        try #require(provider.posts == 2)
        return active
    }

    private func withSecondServer(
        _ env: ProfileHome, check: @MainActor (CodexChannel) async throws -> Void
    ) async throws {
        guard env.test, env.store == "file" else { throw CodexIssue.isolated }
        let process = Process()
        process.executableURL = try await Installation.checked().cli
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.environment = env.environment
        process.currentDirectoryURL = env.work
        process.standardError = FileHandle.nullDevice
        let reader = CodexChannel(stream: Stdio(configure: process), readOnly: false)
        try process.run()
        let result: Result<Void, Error>
        do {
            try await reader.initialize(home: env.home, store: env.store)
            let user = try await reader.request("account/read", ["refreshToken": false])
            guard user["account"] is NSNull else { throw CodexIssue.ownership }
            try await check(reader)
            result = .success(())
        } catch {
            result = .failure(error)
        }
        reader.close()
        // Do not leave a second process holding the temporary history when cleanup starts.
        for _ in 0..<50 where process.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
        if process.isRunning {
            process.terminate()
            for _ in 0..<100 where process.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(!process.isRunning)
        try result.get()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    func sameHomeIsNotTheSameRunningThread() async throws {
        try await FakeProvider.withThread { provider, env, owner, observer, id in
            let failed = try await exhaust(owner, observer, id: id)
            defer { provider.hold = nil }
            let active = try await beginManualTurn(owner, id: id, provider: provider)
            #expect(failed != active)
            try await withSecondServer(env) { reader in
                let (first, current) = try await read(observer, id: id)
                let (second, saved) = try await read(reader, id: id)
                let own = try #require(first["status"] as? JSON)
                let other = try #require(second["status"] as? JSON)
                let originalList = try await observer.request("thread/loaded/list", ["limit": 10])
                let secondList = try await reader.request("thread/loaded/list", ["limit": 10])
                #expect((originalList["data"] as? [String])?.contains(id) == true)
                #expect((secondList["data"] as? [String])?.contains(id) == false)
                #expect(own["type"] as? String == "active")
                #expect(current["id"] as? String == active)
                #expect(current["status"] as? String == "inProgress")
                #expect(other["type"] as? String == "notLoaded")
                #expect(ThreadDecoder.activity(other, turn: saved) == .unknown)
                #expect(saved["id"] as? String == active)
                #expect(saved["status"] as? String == "interrupted")
                #expect(saved["completedAt"] as? Double == nil)
                let (_, after) = try await read(observer, id: id)
                #expect(after["id"] as? String == active)
                #expect(after["status"] as? String == "inProgress")
            }
            provider.hold = nil
            #expect(try await waitFor(observer, id: id, turn: active, status: "completed") == .ended)
            #expect(provider.posts == 2)
        }
    }

    /// Deliberately reproduce a stale producer on a disposable provider. Never use this
    /// path as a GuardProvider. The user finishes between the observer's read and its write.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    func staleUnconditionalStartAfterManualRecovery() async throws {
        try await FakeProvider.withThread { provider, _, owner, observer, id in
            let failed = try await exhaust(owner, observer, id: id)
            let manual = try await start(owner, id: id, marker: UUID())
            try #require(try await waitFor(owner, id: id, turn: manual, status: "completed") == .ended)
            let marker = UUID()
            let late = try await start(observer, id: id, marker: marker)
            #expect(late != manual && late != failed)
            #expect(try await waitFor(owner, id: id, turn: late, status: "completed") == .ended)
            let page = try await owner.request("thread/turns/list", ["threadId": id, "limit": 4, "itemsView": "full"])
            let turns = try #require(page["data"] as? [JSON])
            #expect(turns.compactMap { $0["id"] as? String } == [late, manual, failed])
            #expect(turns.first.flatMap { ThreadDecoder.receipt($0, matching: marker) } == marker)
            #expect(provider.posts == 3)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    func lateStartDuringManualRecovery() async throws {
        try await FakeProvider.withThread { provider, _, owner, observer, id in
            let failed = try await exhaust(owner, observer, id: id)
            defer { provider.hold = nil }
            let manualTag = UUID()
            let active = try await beginManualTurn(owner, id: id, provider: provider, marker: manualTag)
            let marker = UUID()
            let late = try await start(observer, id: id, marker: marker)
            #expect(late == active)
            provider.hold = nil
            _ = try await waitFor(owner, id: id, turn: late, status: "completed")
            let page = try await owner.request("thread/turns/list", ["threadId": id, "limit": 5, "itemsView": "full"])
            let turns = try #require(page["data"] as? [JSON])
            #expect(turns.compactMap { $0["id"] as? String } == [active, failed])
            let latest = try #require(turns.first)
            #expect(ThreadDecoder.receipt(latest, matching: manualTag) == manualTag)
            #expect(ThreadDecoder.receipt(latest, matching: marker) == marker)
            #expect(provider.posts == 3)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    func onlyOriginalServerCanRejoinLoadedThread() async throws {
        try await FakeProvider.withThread { provider, env, owner, observer, id in
            let failed = try await exhaust(owner, observer, id: id)
            let params: JSON = ["threadId": id, "excludeTurns": true]
            try await withSecondServer(env) { other in
                let (savedThread, savedTurn) = try await read(other, id: id)
                let state = try #require(savedThread["status"] as? JSON)
                #expect(state["type"] as? String == "notLoaded")
                #expect(savedTurn["id"] as? String == failed)
                #expect(savedTurn["status"] as? String == "failed")
                #expect((savedTurn["error"] as? JSON)?["codexErrorInfo"] as? String == "usageLimitExceeded")
                #expect(savedTurn["completedAt"] as? Double != nil)
                #expect(ThreadDecoder.activity(state, turn: savedTurn) == .unknown)
                // Control: a second connection to the original backend can rejoin.
                let result = try await observer.request("thread/resume", params)
                #expect((result["thread"] as? JSON)?["id"] as? String == id)
                // The independent server cannot acquire even a failed or idle thread.
                await #expect(throws: CodexIssue.rejected) {
                    _ = try await other.request("thread/resume", params)
                }
                defer { provider.hold = nil }
                let active = try await beginManualTurn(owner, id: id, provider: provider)
                await #expect(throws: CodexIssue.rejected) {
                    _ = try await other.request("thread/resume", params)
                }
                provider.hold = nil
                try #require(try await waitFor(owner, id: id, turn: active, status: "completed") == .ended)
                await #expect(throws: CodexIssue.rejected) {
                    _ = try await other.request("thread/resume", params)
                }
                #expect(provider.posts == 2)
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    func queueOnSeparateServerLeavesPendingInputInOriginalThread() async throws {
        try await FakeProvider.withThread { provider, env, owner, observer, id in
            let failed = try await exhaust(owner, observer, id: id)
            try await withSecondServer(env) { other in
                let marker = UUID().uuidString
                let response = try await other.request(
                    "thread/queue/add",
                    [
                        "threadId": id, "clientUserMessageId": marker,
                        "input": [["type": "text", "text": "test queue", "text_elements": [String]()] as JSON],
                    ])
                let queued = try #require((response["queuedSubmission"] as? JSON)?["id"] as? String)
                await #expect(throws: CodexIssue.rejected) {
                    _ = try await other.request("thread/queue/start", ["threadId": id, "queuedSubmissionId": queued])
                }
                let page = try await owner.request("thread/queue/list", ["threadId": id, "limit": 2])
                let data = try #require(page["data"] as? [JSON])
                #expect(data.count == 1)
                #expect(data.first?["id"] as? String == queued)
                #expect(data.first?["clientUserMessageId"] as? String == marker)
                let (_, last) = try await read(owner, id: id)
                #expect(last["id"] as? String == failed)
                #expect(last["status"] as? String == "failed")
                #expect(provider.posts == 1)
            }
        }
    }
}

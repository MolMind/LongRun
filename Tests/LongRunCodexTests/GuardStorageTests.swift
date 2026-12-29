import Foundation
import Testing
import LongRunCore
@testable import LongRunCodex

@MainActor struct GuardStorageTests {
    @Test(.serialized, .enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"), arguments: [false, true], [false, true])
    func archiveAfterSwitch(daily: Bool, existingFolders: Bool) async throws {
        let index = daily ? nil : UUID()
        var original: Backend?
        try await FakeProvider.withThread(guardIndex: index, onBackend: { original = $0 }) { service, env, owner, monitor, id in
            service.failFirst = false
            let turn = try await SessionCheck.textTurn(owner, id, "Temporary session")
            try await SessionCheck.wait("completed turn") {
                try await SessionCheck.history(owner, id).first?["status"] as? String == "completed"
            }
            let response = try await owner.request("project/create", [
                "idempotencyKey": UUID().uuidString, "name": "Test", "roots": [["path": env.work.path]]
            ])
            let project = try #require((response["project"] as? JSON)?["id"] as? String)
            owner.close()
            monitor.close()
            await original?.stop()
            let root = env.folder.deletingLastPathComponent().deletingLastPathComponent()
            // The main window's original .codex must be outside LongRun's profile tree.
            let other = try ProfileHome(id: UUID(), testingIn: daily ? root.appending(path: "LongRun") : root)
            var config = try String(contentsOf: env.home.appending(path: "config.toml"), encoding: .utf8)
            if daily { config = "sqlite_home = \"\(env.home.path)\"\n" + config }
            try PrivateFiles.write(Data(config.utf8), to: other.home.appending(path: "config.toml"))
            if existingFolders {
                for directory in ["sessions", "archived_sessions"] {
                    try PrivateFiles.directory(other.home.appending(path: directory))
                }
            }
            let backend = try await Backend(other, installation: Installation.checked(), guardIndex: index)
            do {
                try await backend.ready()
                let link = try CodexConnection(other, endpoint: backend.endpoint)
                defer { link.close() }
                try await link.connect()
                try #require(try await link.isSignedOut())
                let projects = try await link.request("project/list")
                #expect((projects["data"] as? [JSON])?.first?["id"] as? String == project)
                let workspace = try #require(daily ? GuardWorkspace(profile: other, dailyHome: env.home) : backend.workspace)
                let expected = daily ? env.home.path : original?.workspace?.index.path
                #expect(workspace.desktopEnvironment["CODEX_HOME"] == expected)
                #expect(workspace.desktopEnvironment["CODEX_SQLITE_HOME"] == expected)
                #expect(workspace.home == other.home)
                try await desktopArchiveCycle(workspace: workspace, link: link, id: id)
                #expect(try await SessionCheck.history(link, id).first?["id"] as? String == turn)
            } catch { await backend.stop(); throw error }
            await backend.stop()
        }
    }

    private func desktopArchiveCycle(workspace: GuardWorkspace, link: CodexConnection, id: String) async throws {
        let relay = try Relay(endpoint: link.endpoint, workspace: workspace)
        let session = URLSession(configuration: .ephemeral)
        let socket = session.webSocketTask(with: try await relay.start())
        socket.resume()
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer {
            timeout.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
            relay.stop()
        }
        func send(_ message: JSON) async throws {
            let bytes = try JSONSerialization.data(withJSONObject: message)
            try await socket.send(.string(String(decoding: bytes, as: UTF8.self)))
        }
        func request(_ method: String, params: JSON, key: AnyHashable, notice: String? = nil) async throws {
            try await send(["method": method, "id": key.base, "params": params])
            var result = false
            var notified = notice == nil
            while !result || !notified {
                guard case .string(let message) = try await socket.receive(),
                      let frame = try JSONSerialization.jsonObject(with: Data(message.utf8)) as? JSON else { throw CodexIssue.incompatible }
                if frame["id"] as? AnyHashable == key {
                    try #require(frame["error"] == nil, "Unexpected response: \(message)")
                    result = frame["result"] is JSON
                }
                if let notice, frame["method"] as? String == notice {
                    notified = (frame["params"] as? JSON)?["threadId"] as? String == id
                }
            }
        }
        try await request("initialize", params: [
            "clientInfo": ["name": "longrun", "version": "dev"], "capabilities": ["experimentalApi": true]
        ], key: 1)
        try await send(["method": "initialized"])
        try await request("thread/resume", params: ["threadId": id], key: 2)
        try await request("thread/archive", params: ["threadId": id], key: "archive-test", notice: "thread/archived")
        #expect(try await SessionCheck.entry(link, id, archived: true) != nil)
        #expect(try await SessionCheck.entry(link, id) == nil)
        try await request("thread/unarchive", params: ["threadId": id], key: 4, notice: "thread/unarchived")
        #expect(try await SessionCheck.entry(link, id, archived: true) == nil)
        #expect(try await SessionCheck.entry(link, id) != nil)
    }
}

struct ArchiveSafetyTests {
    @Test func onlyKnownDirectoryErrorsAreEligible() {
        let action = ArchiveAction(thread: UUID().uuidString, restore: false)
        #expect(action.isDirectoryError(["code": -32600, "message": "rollout path `x` must be in sessions directory"]))
        #expect(!action.isDirectoryError(["code": -32600, "message": "thread is busy"]))
        #expect(!action.isDirectoryError(["code": -32603, "message": "failed to resolve archived directory `x`"]))
        #expect(!action.isDirectoryError(["code": -32603, "message": "failed to archive session: permission denied"]))
    }

    @Test func onlyOriginalWorkspaceRolloutsAreEligible() throws {
        let root = try PrivateFiles.directory(URL.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        let home = try PrivateFiles.directory(root.appending(path: ".codex"))
        let profile = try ProfileHome(id: UUID(), testingIn: root)
        let daily = GuardWorkspace(profile: profile, dailyHome: home)
        let pool = try GuardWorkspace(profile: profile, pool: UUID())
        let id = UUID().uuidString.lowercased()
        let sessions = try PrivateFiles.directory(home.appending(path: "sessions"))
        let file = sessions.appending(path: "rollout-test-" + id + ".jsonl")
        try PrivateFiles.write(Data(), to: file)
        let path = try #require(realpath(file.path, nil))
        defer { free(path) }
        let canonical = String(cString: path)
        _ = try daily.owner(path: canonical, thread: id, archived: false)
        #expect(throws: CodexIssue.ownership) { try pool.owner(path: canonical, thread: id, archived: false) }
        #expect(throws: CodexIssue.ownership) { try daily.owner(path: canonical, thread: id, archived: true) }
        #expect(throws: CodexIssue.ownership) { try daily.owner(path: canonical, thread: UUID().uuidString, archived: false) }
        try FileManager.default.createSymbolicLink(at: home.appending(path: "archived_sessions"), withDestinationURL: root)
        #expect(throws: CodexIssue.ownership) { try daily.owner(path: canonical, thread: id, archived: false) }
    }

    @Test func fragmentedTCPReadsPreserveFramesAndStreamLargeMessages() throws {
        let small = try ArchiveFrames.encode(["id": 1, "result": [:] as JSON])
        let large = try ArchiveFrames.encode(["data": String(repeating: "x", count: 100_000)])
        let ping = Data([0x89, 0])
        let bytes = large + ping + small
        var stream = ArchiveFrames()
        var raw = Data()
        var parsed: [Data] = []
        for offset in stride(from: 0, to: bytes.count, by: 7) {
            for chunk in stream.consume(bytes[offset..<min(offset + 7, bytes.count)], masked: false) {
                raw += chunk.raw
                if let body = chunk.text { parsed.append(body) }
            }
        }
        #expect(raw == bytes)
        #expect(parsed == [Data(small.dropFirst(2))])
        var client = ArchiveFrames()
        let mask: [UInt8] = [42, 13, 194, 60]
        let body = Data("thread/archive".utf8)
        let masked = Data([0x81, UInt8(body.count) | 128] + mask + body.enumerated().map { $1 ^ mask[$0 % 4] })
        let decoded = masked.flatMap { client.consume(Data([$0]), masked: true) }
        #expect(decoded.count == 1 && decoded.first?.text == body && decoded.first?.raw == masked)
    }
}

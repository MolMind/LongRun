import Foundation
import Testing
import LongRunCore
@testable import LongRunCodex

@MainActor struct ProtocolTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    func officialEmptyServer() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = try ProfileHome(id: UUID(), testingIn: root)
        let install = try Installation()
        let backend = try Backend(profile, installation: install)
        do {
            try await backend.ready()
            #expect(throws: StorageError.self) { try Backend(profile, installation: install) }
            let wrongOwner = Endpoint(instance: UUID(), pid: getpid(), socketID: backend.endpoint.socketID)
            #expect(throws: CodexIssue.ownership) { try UnixPeer(endpoint: wrongOwner) }
            let link = try CodexConnection(profile, endpoint: backend.endpoint)
            try await link.connect()
            defer { link.close() }
            let empty = try await link.isSignedOut()
            #expect(empty)
            let sessions = try await link.request("accountSession/list", ["refreshWorkspaceMetadata": false])
            #expect((sessions["sessions"] as? [JSON])?.isEmpty == true)
            // Exercise the actual selection path, cancelling before opening a browser.
            let member = Profile(owner: "test", account: "test", name: "Test")
            var offered = false
            do {
                _ = try await link.selectMainMember([member], replacing: nil, open: { url in
                    offered = url.scheme == "https"
                    return false
                }, validate: { _ in })
                Issue.record("An empty profile cannot be selected without sign-in")
            } catch CodexIssue.login {}
            #expect(offered)
            #expect(try await link.isSignedOut())
            let list = try await link.request("thread/list", ["limit": 2])
            #expect((list["data"] as? [JSON])?.isEmpty == true)
            await backend.stop()
            #expect(!backend.running)
            #expect(!FileManager.default.fileExists(atPath: profile.endpoint.path))
        } catch {
            await backend.stop()
            throw error
        }
    }
}

extension ProtocolTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    func standbyPipeAndExclusiveRefresh() async throws {
        try await exerciseStandby(rounds: 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_STRESS_CODEX"] == "1"))
    func p6TwoEmptyProfilesTwentyRoundsFiveTestProcessLosses() async throws {
        try await exerciseStandby(rounds: 20)
    }

    private func exerciseStandby(rounds: Int) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = try [UUID(), UUID()].map { try ProfileHome(id: $0, testingIn: root) }
        let install = try Installation()
        for i in 0..<rounds {
            let profile = profiles[i % 2]
            let backend = try Backend(profile, installation: install, standby: true)
            do {
                try await backend.ready()
                let session = try CodexConnection(standby: backend)
                try await session.connect()
                let signedOut = try await session.isSignedOut()
                #expect(signedOut)
                #expect(throws: StorageError.self) { try Backend(profile, installation: install) }
                if i % 4 == 2 {
                    guard backend.profile.test, backend.profile.folder.path.hasPrefix(root.path),
                        backend.process.isRunning, backend.process.processIdentifier == backend.endpoint.pid,
                        backend.process.executableURL == install.cli
                    else { throw CodexIssue.ownership }
                    #expect(kill(backend.process.processIdentifier, SIGKILL) == 0)
                    for _ in 0..<100 where backend.process.isRunning { try await Task.sleep(for: .milliseconds(20)) }
                }
                session.close()
                await backend.stop()
                #expect(!backend.running)
                #expect(!FileManager.default.fileExists(atPath: profile.endpoint.path))
                #expect(!FileManager.default.fileExists(atPath: profile.home.appending(path: "auth.json").path))
            } catch {
                await backend.stop()
                throw error
            }
        }
    }
}

extension ProtocolTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    func p2DedicatedConfigurationInEmptyOfficialServer() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = try ProfileHome(id: UUID(), testingIn: root)
        let settings = """
            cli_auth_credentials_store = "file"
            model = "gpt-longrun-fixture"
            model_reasoning_effort = "high"
            approval_policy = "on-request"
            sandbox_mode = "read-only"
            [analytics]
            enabled = false
            [feedback]
            enabled = false
            [mcp_servers.fixture]
            enabled = false
            command = "/usr/bin/false"
            """
        let config = profile.home.appending(path: "config.toml")
        try PrivateFiles.write(Data(settings.utf8), to: config)
        try PrivateFiles.write(Data("Local test".utf8), to: profile.work.appending(path: "AGENTS.md"))
        let skills = try PrivateFiles.directory(profile.home.appending(path: "skills"))
        let example = try PrivateFiles.directory(skills.appending(path: "local-fixture"))
        let skill = "---\nname: local-fixture\ndescription: Verify isolated discovery.\n---\nLocal fixture."
        try PrivateFiles.write(Data(skill.utf8), to: example.appending(path: "SKILL.md"))
        let backend = try Backend(profile, installation: Installation(), standby: true)
        do {
            try await backend.ready()
            let link = try CodexConnection(standby: backend)
            defer { link.close() }
            try await link.connect()
            guard try await link.isSignedOut() else { throw CodexIssue.ownership }
            let report = try await link.inspectEnvironment()
            #expect(report.model == "gpt-longrun-fixture")
            #expect(report.effort == "高")
            #expect(report.approval == "按需审批")
            #expect(report.sandbox == "只读")
            #expect(report.instructions == true)
            #expect((report.enabledSkills ?? 0) >= 1)
            #expect(report.configuredServers == 1)
            #expect(try Data(contentsOf: config) == Data(settings.utf8))
            #expect(!FileManager.default.fileExists(atPath: profile.home.appending(path: "auth.json").path))
            link.close()
            await backend.stop()
        } catch {
            await backend.stop()
            throw error
        }
    }
}

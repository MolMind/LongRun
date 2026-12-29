import Foundation
import Testing
import LongRunCore
@testable import LongRunCodex

@MainActor struct ProtocolTests {
    @Test func checksUpdatedBuildWithoutRestartingLongRun() throws {
        let app = URL.temporaryDirectory.appending(path: UUID().uuidString + ".app")
        defer { try? FileManager.default.removeItem(at: app) }
        let file = app.appending(path: "Contents/Info.plist")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        func update(_ version: String, _ build: String) throws {
            let info = ["CFBundleIdentifier": Installation.bundleID, "CFBundleShortVersionString": version,
                        "CFBundleVersion": build]
            try PropertyListEncoder().encode(info).write(to: file, options: .atomic)
        }
        try update("26.1218.51550", "48034")
        let before = try Installation.validateBuild(at: app)
        try update("26.1218.102019", "49173")
        let updated = try Installation.validateBuild(at: app)
        #expect(before != updated)

        // An in-place update can also replace only the embedded executable.
        // Keep version, length, and modification time unchanged on purpose.
        let cli = app.appending(path: "Contents/codex")
        let mtime = Date(timeIntervalSince1970: 1700000000)
        func replaceCLI(_ content: String) throws -> String {
            try Data(content.utf8).write(to: cli, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: cli.path)
            return try Installation.revision(at: app, cli: cli)
        }
        let initial = try replaceCLI("initial")
        let replacement = try replaceCLI("updated")
        #expect(initial != replacement)
        #expect(try Installation.revision(at: app, cli: cli) == replacement)

        try update("26.1218.102019", "49174")
        #expect(try Installation.validateBuild(at: app) != updated)
        try update("26.1218.102019", "")
        #expect(throws: CodexIssue.unsupported) { _ = try Installation.validateBuild(at: app) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    func officialEmptyServer() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = try ProfileHome(id: UUID(), testingIn: root)
        let install = try await Installation.checked()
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
            let member = Profile(owner: "test", account: "test", name: "Test")
            #expect(try await link.currentMainMember([member]) == nil)
            // Exercise the official authorization dispatcher only in this
            // temporary signed-out home, cancelling before opening a browser.
            let response = try await link.request("account/login/start", ["type": "chatgpt"])
            var offered = false
            do {
                try await link.completeLogin(response) { url in
                    offered = url.scheme == "https"
                    return false
                }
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
        let install = try await Installation.checked()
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
        let backend = try await Backend(profile, installation: Installation.checked(), standby: true)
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

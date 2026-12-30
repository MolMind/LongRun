import Darwin
import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

@MainActor struct InstanceSwitchTests {
    private func fake(_ account: String) throws -> LoginValue {
        try LoginValue(JSONSerialization.data(withJSONObject: [
            "auth_mode": "chatgpt", "tokens": ["account_id": account, "access_token": "simulated-only"]
        ] as JSON))
    }

    private func temporary(_ work: (URL) throws -> Void) throws {
        let root = try PrivateFiles.directory(URL.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        try work(root)
    }

    @Test func opaqueLoginLimitedToSelectedWebAccount() throws {
        let value = try fake("A")
        var profile = Profile(owner: "one", account: PrivateFiles.fingerprint("A"), name: "member")
        try value.check(profile)
        #expect(!String(reflecting: value).contains("simulated-only"))
        #expect(throws: CodexIssue.identity) { try fake("B").check(profile) }
        profile.source = .apiKey
        #expect(throws: CodexIssue.identity) { try value.check(profile) }
        #expect(throws: CodexIssue.credentialStore) { _ = try LoginValue(Data("malformed".utf8)) }
    }

    @Test func commitAndRollbackWithoutDeletingNewerSignIn() throws {
        try temporary { root in
            let store = try LoginStore.resolve("file", home: root)
            let a = try fake("A"), b = try fake("B"), c = try fake("C")
            let first = try LoginChange(destination: store, selected: a)
            try first.commit()
            #expect(try store.read() == a)
            try first.rollback()
            #expect(try store.read() == nil)
            try first.commit()
            let change = try LoginChange(destination: store, selected: b)
            try change.commit()
            #expect(try store.read() == b)
            try change.rollback()
            #expect(try store.read() == a)
            try store.replace(a, with: c)
            #expect(throws: CodexIssue.credentialChanged) { try change.commit() }
            #expect(try store.read() == c)
            try store.replace(c, with: b)
            #expect(throws: CodexIssue.credentialChanged) { try change.commit() }
            #expect(try store.read() == b)
            try store.replace(b, with: a)
            try change.commit()
            try store.replace(b, with: c)
            #expect(throws: CodexIssue.rollbackUncertain) { try change.rollback() }
            #expect(try store.read() == c)
        }
    }

    @Test func rejectsLinksPublicLoginAndUnknownStore() throws {
        try temporary { root in
            let store = LoginStore.file(root)
            #expect(throws: CodexIssue.credentialStore) { _ = try LoginStore.resolve("ephemeral", home: root) }
            let file = root.appending(path: "auth.json")
            let other = root.appending(path: "other")
            try PrivateFiles.write(Data("{}".utf8), to: other)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
            #expect(throws: StorageError.self) { _ = try store.read() }
            try FileManager.default.removeItem(at: file)
            try FileManager.default.linkItem(at: other, to: file)
            #expect(throws: StorageError.self) { _ = try store.read() }
            try FileManager.default.removeItem(at: file)
            try PrivateFiles.write(Data("{}".utf8), to: file)
            #expect(chmod(file.path, 0o644) == 0)
            #expect(throws: StorageError.self) { _ = try store.read() }
            #expect(try Data(contentsOf: other) == Data("{}".utf8))
        }
    }

    @Test func poolOwnsStableWorkspaceAndLegacyIndex() throws {
        try temporary { root in
            let a = try ProfileHome(id: UUID(), testingIn: root)
            let b = try ProfileHome(id: UUID(), testingIn: root)
            let environment = UUID()
            let index = try GuardWorkspace(profile: a, pool: environment)
            let first = try ProfileHome(instance: environment, account: a)
            let second = try ProfileHome(instance: environment, account: b)
            let third = try ProfileHome(instance: UUID(), account: b)
            #expect(first.home == index.index)
            #expect(first.home == second.home && first.window == second.window && first.work == second.work)
            #expect(first.system == second.system && first.instanceLock == second.instanceLock)
            #expect(second.window != third.window && second.home != third.home)
            #expect(a.home != first.home && b.home != first.home && first.endpoint != second.endpoint)
            let endpoint = Endpoint(instance: UUID(), pid: 0, socketID: UUID(), desktop: 12, launched: Date(),
                                    environmentID: environment, codexHome: first.home.path)
            #expect(endpoint.isNative && !endpoint.validSocket())
            #expect(try b.runtime(for: endpoint).home == second.home)
            var tampered = endpoint
            tampered.codexHome = third.home.path
            #expect(throws: CodexIssue.ownership) { _ = try b.runtime(for: tampered) }
            let lock = try FileLease(first.instanceLock)
            defer { withExtendedLifetime(lock) {} }
            #expect(throws: StorageError.self) { _ = try FileLease(second.instanceLock) }
        }
    }

    @Test func missingWriteMethodDisablesOnlyControl() throws {
        let methods = ["account/read", "thread/list", "thread/read", "thread/loaded/list", "thread/turns/list",
                       "thread/queue/list", "thread/resume", "turn/interrupt", "turn/start"]
        func schema(_ list: [String]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["oneOf": list.map { ["properties": ["method": ["enum": [$0]]]] }])
        }
        #expect(try CodexCapabilities.supportsControl(schema(methods)))
        for missing in methods {
            #expect(try !CodexCapabilities.supportsControl(schema(methods.filter { $0 != missing })))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    func signedBuildPassesIndependentProbes() async throws {
        let installation = try await Installation.checked()
        try await CodexCapabilities.require(.account, installation: installation)
        try await CodexCapabilities.require(.control, installation: installation)
        try await Accounts().prepareControl()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    func signedServerConnectsFromAccountToInstanceDirectory() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = UUID()
        for _ in 0..<2 {
            let account = try ProfileHome(id: UUID(), testingIn: root)
            let instance = try ProfileHome(instance: pool, account: account)
            let backend = try await Backend(instance, installation: Installation.checked(), guardIndex: pool)
            do {
                try await backend.ready()
                var endpoint = backend.endpoint
                endpoint.environmentID = pool
                try PrivateFiles.store(endpoint, at: account.endpoint)
                let channel = try CodexConnection(account, endpoint: endpoint)
                defer { channel.close() }
                try await channel.connect()
                #expect(channel.profile.home == instance.home)
                #expect(try await channel.isSignedOut())
                #expect(try await channel.list("thread/loaded/list").isEmpty)
            } catch { await backend.stop(); throw error }
            await backend.stop()
        }
    }
}

extension InstanceSwitchTests {
    @Test func failedVerificationAndLaunchRollBackOnlyTheirOwnChanges() async throws {
        let root = try PrivateFiles.directory(URL.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try fake("original"), replacement = try fake("replacement")
        let store = LoginStore.file(root)
        try store.replace(nil, with: original)
        let change = try LoginChange(destination: store, selected: replacement)
        var calls = [String]()
        @MainActor func run(_ failure: String) async throws -> String {
            try await change.activate(idle: { true }, verify: {
                #expect(try store.read() == replacement)
                calls.append("verified")
                if failure == "verify" { throw CodexIssue.mainIdentity }
            }, save: {
                calls.append("recorded")
                if failure == "save" { throw StorageError.write }
            }, restore: {
                let current = try store.read()
                #expect(current == original)
                calls.append("restored")
            }, launch: {
                calls.append("launch")
                if failure == "launch" { throw CodexIssue.mainWindow }
                return "ok"
            })
        }
        await #expect(throws: CodexIssue.mainIdentity) { _ = try await run("verify") }
        #expect(calls == ["verified"])
        #expect(try store.read() == original)
        calls = []
        await #expect(throws: StorageError.self) { _ = try await run("save") }
        #expect(calls == ["verified", "recorded", "restored"])
        #expect(try store.read() == original)
        calls = []
        await #expect(throws: CodexIssue.mainWindow) { _ = try await run("launch") }
        #expect(calls == ["verified", "recorded", "launch", "restored"])
        #expect(try store.read() == original)
        calls = []
        #expect(try await run("") == "ok")
        #expect(calls == ["verified", "recorded", "launch"])
        #expect(try store.read() == replacement)
    }

    @Test func noRollbackUnderLiveRendererOrChangedLogin() async throws {
        for conflict in ["window", "changed", "pending"] {
            let root = try PrivateFiles.directory(URL.temporaryDirectory.appending(path: UUID().uuidString))
            defer { try? FileManager.default.removeItem(at: root) }
            let store = LoginStore.file(root)
            let a = try fake("A"), b = try fake("B"), c = try fake("C")
            try store.replace(nil, with: a)
            let change = try LoginChange(destination: store, selected: b)
            var idle = true
            await #expect(throws: CodexIssue.rollbackUncertain) {
                try await change.activate(idle: { idle }, verify: {}, save: {}, restore: {
                    Issue.record("Must preserve the mapping until a fresh identity check")
                }, launch: { () async throws -> Void in
                    switch conflict {
                    case "window": idle = false
                    case "changed": try store.replace(b, with: c)
                    default: throw CodexIssue.rollbackUncertain
                    }
                    throw CodexIssue.timeout
                })
            }
            #expect(try store.read() == (conflict == "changed" ? c : b))
        }
    }

    @Test func seedOnlyMissingPackagesOncePerEnvironment() async throws {
        let root = try PrivateFiles.directory(URL.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        let account = try ProfileHome(id: UUID(), testingIn: root)
        let pool = UUID()
        let runtime = try ProfileHome(instance: pool, account: account)
        let skills = try PrivateFiles.directory(account.home.appending(path: "skills"))
        let skill = try PrivateFiles.directory(skills.appending(path: "sample"))
        for name in ["SKILL.md", "auth.json", "config.toml", ".env.local"] {
            try PrivateFiles.write(Data(name.utf8), to: skill.appending(path: name))
        }
        try await runtime.seedTools(from: account)
        let folder = runtime.home.appending(path: "skills/sample")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["SKILL.md"])
        try FileManager.default.removeItem(at: folder)
        try await runtime.seedTools(from: account)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(FileManager.default.fileExists(atPath: skill.appending(path: "SKILL.md").path))
    }
}

struct DraftRecoveryTests {
    @Test func manualDiscoveryRequiresALocalCodexConversation() throws {
        let id = UUID().uuidString
        let local = try #require(URL(string: "app://codex/local/" + id))
        let idle = try #require(URL(string: "app://codex/index.html#/local/" + id))
        let remote = try #require(URL(string: "https://example.invalid/local/" + id))
        #expect(MainDraft.route(local, allowed: [id]) == id)
        #expect(MainDraft.route(idle, allowed: nil) == id)
        #expect(MainDraft.route(local, allowed: [UUID().uuidString]) == nil)
        #expect(MainDraft.route(remote, allowed: nil) == nil)
        #expect(MainDraft.route(remote, allowed: [id]) == nil)
        #expect(MainDraft.route(local.appending(path: "extra"), allowed: nil) == nil)
    }

    @Test func onlyFillAnEmptyMatchingComposer() {
        let id = UUID().uuidString
        let draft = MainDraft(text: "unsent", thread: id, selection: nil, source: 42)
        #expect(draft.action(thread: nil, value: nil) == .wait)
        #expect(draft.action(thread: UUID().uuidString, value: "") == .wait)
        #expect(draft.action(thread: id, value: "new input") == .preserve)
        #expect(draft.action(thread: id, value: draft.text) == .restored)
        #expect(draft.action(thread: id, value: "") == .fill)
        #expect(MainDraft.composer(role: "AXTextArea", classes: ["ProseMirror"], hint: ""))
        #expect(!MainDraft.composer(role: "AXTextArea", classes: ["ProseMirror"], hint: "搜索"))
        #expect(!MainDraft.composer(role: "AXTextField", classes: ["ProseMirror"], hint: "Ask Codex"))
    }
}

extension InstanceSwitchTests {
    @Test func repeatedLoginKeepsMembershipAndChecksBothIdentities() throws {
        var old = Profile(owner: "user", account: "A", name: "work", poolID: UUID())
        old.needsLogin = true
        old.readFailed = true
        let fresh = Profile(owner: "user", account: "A", name: "new")
        for source: Profile.Source? in [nil, .linkedCodex] {
            old.source = source
            let result = try old.renewingLogin(from: fresh)
            #expect(result.id == old.id && result.name == old.name && result.poolID == old.poolID)
            #expect(result.source == nil && !result.needsLogin && !result.readFailed)
        }
        for other in [Profile(owner: "other", account: "A", name: ""), Profile(owner: "user", account: "B", name: "")] {
            #expect(throws: CodexIssue.identity) { try old.renewingLogin(from: other) }
        }
    }

    @Test func repeatedLoginMovesOnlyVerifiedCredentialsAndRollsBack() throws {
        try temporary { root in
            let target = LoginStore.file(root)
            let pending = LoginStore.file(try PrivateFiles.directory(root.appending(path: "pending")))
            let old = try fake("old"), fresh = try fake("A")
            try target.replace(nil, with: old)
            try pending.replace(nil, with: fresh)
            let profile = Profile(owner: "user", account: PrivateFiles.fingerprint("A"), name: "")
            let other = Profile(owner: "user", account: PrivateFiles.fingerprint("B"), name: "")
            #expect(throws: CodexIssue.identity) { try pending.transfer(other, to: target) {} }
            #expect(throws: StorageError.write) { try pending.transfer(profile, to: target) { throw StorageError.write } }
            #expect(try pending.read() == fresh)
            #expect(try target.read() == old)
            try pending.transfer(profile, to: target) {}
            #expect(try pending.read() == nil)
            #expect(try target.read() == fresh)
        }
    }
}

extension InstanceSwitchTests {
    @Test func repeatedAPIKeyRestoresMissingLoginOnlyForMatchingFingerprint() throws {
        try temporary { root in
            let target = LoginStore.file(root)
            let pending = LoginStore.file(try PrivateFiles.directory(root.appending(path: "pending")))
            let raw = "sk-" + String(repeating: "x", count: 30)
            let digest = try PlatformKey(raw, allowJSON: false).fingerprint
            let login = try LoginValue(JSONSerialization.data(withJSONObject: ["OPENAI_API_KEY": raw]))
            try pending.replace(nil, with: login)
            var wrong = Profile(owner: "other", account: "other", name: "")
            wrong.source = .apiKey
            #expect(throws: CodexIssue.identity) { try pending.transfer(wrong, to: target) {} }
            var fresh = Profile(owner: digest, account: digest, name: "")
            fresh.source = .apiKey
            try pending.transfer(fresh, to: target) {}
            #expect(try target.read() == login)
            #expect(try pending.read() == nil)
        }
    }
}

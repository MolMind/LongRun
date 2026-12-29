import AppKit
import LongRunCore

/// Tracks only the destination and a digest of the last known library copy.
/// A refreshed login may flow back only after the official server confirms
/// the same user and workspace. Never use a user-provided filesystem path.
struct LoginBinding: Codable, Equatable {
    let id: UUID
    let owner: String
    let account: String
    let environment: UUID?
    let mode: String
    var libraryDigest: String
    private static var file: URL { PrivateFiles.root.appending(path: "instance-logins.json") }

    static func load() throws -> [Self] {
        let rows = try PrivateFiles.read([Self].self, from: file) ?? []
        guard Set(rows.map(\.environment)).count == rows.count, Set(rows.map(\.id)).count == rows.count
        else { throw StorageError.invalid }
        return rows
    }

    static func save(_ entries: [Self]) throws { try PrivateFiles.store(entries, at: file) }

    static func acquire() throws -> FileLease {
        try FileLease(PrivateFiles.root.appending(path: "instance-switch.lock"))
    }

    func detach() throws {
        let lock = try Self.acquire()
        defer { withExtendedLifetime(lock) {} }
        try detachLocked()
    }

    func detachLocked() throws {
        var entries = try Self.load()
        guard let index = entries.firstIndex(of: self) else { throw CodexIssue.credentialChanged }
        entries.remove(at: index)
        try Self.save(entries)
    }

    var profile: Profile { Profile(id: id, owner: owner, account: account, name: "") }
    func runtime() throws -> ProfileHome? {
        try environment.map {
            try ProfileHome(instance: $0, account: ProfileHome(id: id, createIfMissing: false), create: false)
        }
    }
}

@MainActor extension Accounts {
    static var dailyHome: URL { FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex") }

    package func mainMember(_ profiles: [Profile]) async throws -> Profile? {
        guard !switchingInstance else { throw StorageError.busy }
        return try await localChannel(history: false, switching: false, proxy: Desktop.mainEndpoint() != nil) {
            try await $0.currentMainMember(profiles)
        }
    }

    /// An account row can refer to the currently running default instance.
    /// Never infer its identity just from an old PID or a persisted projection.
    package func activateMainIfCurrent(_ profile: Profile, recognized: Bool) async throws -> Bool {
        guard let app = try Desktop.mainApplication() else { return false }
        let mapped = try LoginBinding.load().contains {
            $0.environment == nil && $0.id == profile.id && $0.owner == profile.owner && $0.account == profile.account
        }
        guard recognized || mapped, try await mainMember([profile]) != nil else { return false }
        guard !switchingInstance, !app.isTerminated, try Desktop.mainApplication() == app else { throw CodexIssue.mainChanged }
        if !app.isActive { _ = app.activate(options: []) }
        return true
    }

    private func loginSettings(_ runtime: ProfileHome?) async throws -> (mode: String, model: String?) {
        try await localChannel(history: false, switching: false, proxy: false, runtime: runtime) { channel in
            let response = try await channel.request("config/read", ["includeLayers": false])
            guard let config = response["config"] as? JSON, let mode = config["cli_auth_credentials_store"] as? String
            else { throw CodexIssue.credentialStore }
            return (mode, config["model"] as? String)
        }
    }

    private func matchesLogin(_ profile: Profile, runtime: ProfileHome?) async throws -> Bool {
        try await localChannel(history: false, switching: false, proxy: false, runtime: runtime) { channel in
            try await channel.currentMainMember([profile]) != nil
        }
    }

    /// Keep quota and credit operations on the active credential store. A
    /// separate library reader must never refresh a superseded credential.
    func withProjectedLogin<T: Sendable>(
        _ profile: Profile, mutating: Bool = false, body: (CodexChannel) async throws -> T
    ) async throws -> T? {
        guard !switchingInstance else { throw StorageError.busy }
        guard let binding = try LoginBinding.load().first(where: { $0.id == profile.id }) else { return nil }
        guard binding.account == profile.account, binding.owner == profile.owner else { throw CodexIssue.identity }
        guard active.insert(profile.id).inserted else { throw StorageError.busy }
        defer { active.remove(profile.id) }
        let runtime = try binding.runtime()
        func endpoint() -> Endpoint? { runtime == nil ? Desktop.mainEndpoint() : Desktop.running(profile.id) }
        let managed = endpoint()
        func perform(_ channel: CodexChannel) async throws -> T? {
            let member = try await channel.currentMainMember([profile])
            guard !switchingInstance, endpoint() == managed else { throw StorageError.busy }
            if member == nil {
                // The user changed the login outside LongRun. Forget this
                // projection only, without copying or clearing the new login.
                try binding.detach()
                guard !mutating else { throw CodexIssue.credentialChanged }
                return nil
            }
            return try await body(channel)
        }
        if let managed, !managed.isNative {
            guard managed.codexHome == (runtime?.home ?? Self.dailyHome).path else { throw CodexIssue.ownership }
            let channel = try CodexChannel(endpoint: managed)
            defer { channel.close() }
            try await channel.initialize(home: runtime?.home ?? Self.dailyHome, store: runtime?.store)
            return try await perform(channel)
        }
        return try await localChannel(history: false, switching: mutating, proxy: false, runtime: runtime, perform)
    }

    /// Forgetting a projected account must not log out the user's default
    /// client. A pool's own copy can be removed only after the app has exited
    /// and the official reader has confirmed its exact owner.
    func forgetProjection(_ account: Profile, profile: ProfileHome) async throws -> Removal? {
        guard !switchingInstance, !active.contains(account.id) else { throw StorageError.busy }
        guard let binding = try LoginBinding.load().first(where: { $0.id == account.id }) else { return nil }
        guard binding.owner == account.owner, binding.account == account.account,
              Desktop.running(account.id) == nil else { throw CodexIssue.instanceBusy }
        switchingInstance = true
        defer { switchingInstance = false }
        let lock = try LoginBinding.acquire()
        defer { withExtendedLifetime(lock) {} }
        if let runtime = try binding.runtime() {
            guard try Desktop.idle(runtime) else { throw CodexIssue.instanceBusy }
            let store = try LoginStore.resolve(binding.mode, home: runtime.home)
            if let value = try store.read(), try await matchesLogin(binding.profile, runtime: runtime) {
                try value.check(binding.profile)
                guard try Desktop.idle(runtime) else { throw CodexIssue.instanceBusy }
                try store.replace(value, with: nil)
            }
        } else {
            guard try Desktop.mainIdle() else { throw CodexIssue.instanceBusy }
        }
        try binding.detachLocked()
        return try Self.clearPrivateLogin(profile)
    }

    private func captureRefresh(_ binding: LoginBinding, from destination: LoginStore,
                                runtime: ProfileHome?) async throws {
        let source = try ProfileHome(id: binding.id, createIfMissing: false)
        let library = LoginStore.keyring(source.home)
        guard let old = try library.read(), let now = try destination.read() else { return }
        // An independent browser re-authorization wins over an older projection.
        guard old.digest == binding.libraryDigest else {
            if old == now { return }
            throw CodexIssue.credentialChanged
        }
        guard now != old else { return }
        // External login changes must never be imported over another account.
        guard try await matchesLogin(binding.profile, runtime: runtime) else { return }
        try now.check(binding.profile)
        guard try destination.read() == now else { throw CodexIssue.credentialChanged }
        var entries = try LoginBinding.load()
        guard let i = entries.firstIndex(of: binding) else { throw CodexIssue.credentialChanged }
        try library.replace(old, with: now)
        entries[i].libraryDigest = now.digest
        do { try LoginBinding.save(entries) }
        catch {
            if (try? LoginBinding.load()) != entries { try library.replace(now, with: old) }
            throw error
        }
    }

    /// The instance is stopped before mutation. Verify the new identity with
    /// a short-lived official reader before opening a window or starting work.
    private func switchInstance<T>(to profile: Profile, environment: UUID?, runtime: ProfileHome?,
                                   expectedSource: Profile? = nil, beforeClose: () async throws -> Void, close: () async throws -> Void,
                                   idle: () throws -> Bool, validate: () throws -> Void,
                                   launch: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        try validate()
        guard !switchingInstance, !active.contains(profile.id), !readingLinked else { throw StorageError.busy }
        guard !profile.needsLogin, profile.source == nil,
              profile.current(at: Date())?.usable(at: Date(), for: profile.account) == true
        else { throw CodexIssue.quota }
        switchingInstance = true
        defer { switchingInstance = false }
        let lease = try LoginBinding.acquire()
        defer { withExtendedLifetime(lease) {} }
        let installation = try await install()
        let library = try ProfileHome(id: profile.id, createIfMissing: false)
        let home = runtime?.home ?? Self.dailyHome
        if let runtime {
            try runtime.configure()
            // Use the pool's original index in place. Seed only complete
            // packages missing in the first instance, never its sign-in files.
            if try !Desktop.hasWindow(runtime.window) {
                try await runtime.seedTools(from: library)
            }
        }
        else if !FileManager.default.fileExists(atPath: home.path) { try PrivateFiles.directory(home) }
        let (mode, model) = try await loginSettings(runtime)
        let destination = try LoginStore.resolve(mode, home: home)
        let entries = try LoginBinding.load()
        let outgoing = entries.first { $0.environment == environment }
        if let outgoing, active.contains(outgoing.id) { throw StorageError.busy }
        if let previous = entries.first(where: { $0.id == profile.id && $0.environment != environment }) {
            let other = try previous.runtime()
            if let other {
                guard try Desktop.idle(other) else { throw CodexIssue.instanceBusy }
            } else {
                guard try Desktop.mainIdle() else { throw CodexIssue.instanceBusy }
            }
            let store = try LoginStore.resolve(previous.mode, home: other?.home ?? Self.dailyHome)
            try await captureRefresh(previous, from: store, runtime: other)
        }
        if let outgoing { try await captureRefresh(outgoing, from: destination, runtime: runtime) }
        // The user's default or pool model may differ from the one selected
        // in the library. Check it before interrupting any source turn.
        try await localChannel(history: false, switching: false, proxy: false, runtime: library) { channel in
            guard try await channel.currentMainMember([profile]) != nil else { throw CodexIssue.identity }
            try await channel.checkModel(model)
        }
        let source = LoginStore.keyring(library.home)
        guard let selected = try source.read() else { throw CodexIssue.login }
        try selected.check(profile)
        let change = try LoginChange(destination: destination, selected: selected)
        let previous = try LoginBinding.load()
        if let expectedSource {
            // A live server can still have the old login cached after an
            // independent user sign-in. Verify the actual store as well.
            guard let original = change.original, try await matchesLogin(expectedSource, runtime: runtime)
            else { throw CodexIssue.credentialChanged }
            try original.check(expectedSource)
        }
        func check() async throws {
            let current = try await Installation.checked()
            try validate()
            guard current.revision == installation.revision, try source.read() == selected,
                  try destination.read() == change.original, try LoginBinding.load() == previous
            else { throw CodexIssue.credentialChanged }
        }
        try await check()
        try await beforeClose()
        try await check()
        try await close()
        try await check()
        return try await change.activate(idle: idle, verify: {
            try await localChannel(history: false, switching: false, proxy: false, runtime: runtime) { channel in
                guard try await channel.currentMainMember([profile]) != nil else { throw CodexIssue.mainIdentity }
                try await channel.checkConfiguredModel()
            }
            let current = try await Installation.checked()
            try validate()
            guard current.revision == installation.revision, try source.read() == selected,
                  try LoginBinding.load() == previous else { throw CodexIssue.credentialChanged }
        }, save: {
            var next = previous.filter { $0.environment != environment && $0.id != profile.id }
            next.append(LoginBinding(id: profile.id, owner: profile.owner, account: profile.account,
                                     environment: environment, mode: mode, libraryDigest: selected.digest))
            try LoginBinding.save(next)
        }, restore: { try LoginBinding.save(previous) }, launch: launch)
    }
}

@MainActor extension Accounts {
    package func switchMain(to profile: Profile, controlled: Bool, expected: Endpoint?, expectedApplication: NSRunningApplication? = nil,
                            expectedSource: Profile? = nil, rotation: [Observation]? = nil,
                            beforeClose: () async throws -> Void = {},
                            confirmIdle: () throws -> Void = {},
                            validate: () throws -> Void) async throws {
        if controlled { try await prepareControl() }
        let main = try Desktop.mainApplication()
        let background = expectedSource != nil && main?.isActive != true
        guard rotation == nil || (controlled && expected != nil && expectedSource != nil),
              Desktop.running(profile.id) == nil, Desktop.mainEndpoint() == expected,
              main == (expected.flatMap(Desktop.application) ?? expectedApplication),
              expectedApplication == nil || expectedApplication == main,
              expectedApplication?.isTerminated != true else { throw CodexIssue.mainChanged }
        if controlled, expected == nil, expectedSource == nil, main != nil,
           try await matchesLogin(profile, runtime: nil) {
            // Enabling control on the current member needs no login write.
            guard !switchingInstance, !active.contains(profile.id), !readingLinked else { throw StorageError.busy }
            switchingInstance = true
            defer { switchingInstance = false }
            let lock = try LoginBinding.acquire()
            defer { withExtendedLifetime(lock) {} }
            try validate()
            guard try Desktop.mainApplication() == main, Desktop.mainEndpoint() == nil else { throw CodexIssue.mainChanged }
            try await beforeClose()
            try validate()
            guard try await matchesLogin(profile, runtime: nil), Desktop.mainEndpoint() == nil else { throw CodexIssue.credentialChanged }
            try validate()
            try confirmIdle()
            try await Desktop.closeMain(main)
            try validate()
            guard try Desktop.mainIdle(), try await matchesLogin(profile, runtime: nil) else { throw CodexIssue.credentialChanged }
            try await Desktop.startControlledMain()
            try await verifyMainAccount(profile)
            return
        }
        try await switchInstance(to: profile, environment: nil, runtime: nil, expectedSource: expectedSource, beforeClose: {
            guard try Desktop.mainApplication() == main, Desktop.mainEndpoint() == expected else { throw CodexIssue.mainChanged }
            try await beforeClose()
            if let expected {
                try await localChannel(history: true, switching: false, proxy: true) { channel in
                    try await channel.verifyMainBeforeClose(rotation: rotation, source: expectedSource)
                }
                guard Desktop.mainEndpoint() == expected else { throw CodexIssue.mainChanged }
            }
        }, close: {
            guard Desktop.mainEndpoint() == expected else { throw CodexIssue.mainChanged }
            try confirmIdle()
            try await Desktop.closeMain(main)
        }, idle: {
            try Desktop.mainIdle()
        }, validate: validate) {
            if controlled {
                try await Desktop.startControlledMain(background: background)
                try await verifyMainAccount(profile)
            } else {
                try await Desktop.showMain()
                guard try await matchesLogin(profile, runtime: nil) else { throw CodexIssue.mainIdentity }
            }
        }
    }

    package func openInstance(_ profile: Profile, poolID: UUID?, environment: UUID?, background: Bool,
                              managed: Bool, replacing: (UUID, Endpoint)? = nil, expectedSource: Profile? = nil,
                              beforeClose: () async throws -> Void = {}, confirmIdle: () throws -> Void = {},
                              validate: () throws -> Void = {}) async throws -> Endpoint {
        if managed { try await prepareControl() }
        try validate()
        guard let environment, let poolID else {
            guard !managed, replacing == nil, environment == nil, poolID == nil, profile.source == nil,
                  !profile.needsLogin, !switchingInstance, !active.contains(profile.id),
                  Desktop.running(profile.id) == nil else { throw CodexIssue.instanceBusy }
            switchingInstance = true
            defer { switchingInstance = false }
            let lock = try LoginBinding.acquire()
            defer { withExtendedLifetime(lock) {} }
            if let previous = try LoginBinding.load().first(where: { $0.id == profile.id }) {
                let runtime = try previous.runtime()
                guard try runtime.map({ try Desktop.idle($0) }) ?? Desktop.mainIdle() else { throw CodexIssue.instanceBusy }
                let store = try LoginStore.resolve(previous.mode, home: runtime?.home ?? Self.dailyHome)
                try await captureRefresh(previous, from: store, runtime: runtime)
                guard let latest = try LoginBinding.load().first(where: { $0.id == profile.id }) else {
                    throw CodexIssue.credentialChanged
                }
                try validate()
                try latest.detachLocked()
            }
            try validate()
            return try await Desktop.open(profile, poolID: nil, background: background)
        }
        let library = try ProfileHome(id: profile.id, createIfMissing: false)
        let runtime = try ProfileHome(instance: environment, account: library)
        if let (old, source) = replacing {
            guard Desktop.running(old) == source, source.environmentID == environment, source.poolID == poolID,
                  old == profile.id || Desktop.running(profile.id) == nil else { throw CodexIssue.ownership }
        } else {
            guard Desktop.running(profile.id) == nil, try !Desktop.hasWindow(runtime.window) else { throw CodexIssue.instanceBusy }
        }
        let storedSource = replacing?.1.codexHome == runtime.home.path ? expectedSource : nil
        return try await switchInstance(to: profile, environment: environment, runtime: runtime, expectedSource: storedSource, beforeClose: {
            try await beforeClose()
        }, close: {
            if let (old, source) = replacing {
                guard Desktop.running(old) == source else { throw CodexIssue.mainChanged }
                try confirmIdle()
                try await Desktop.stop(old)
            }
        }, idle: { try Desktop.idle(runtime) }, validate: validate) {
            try await Desktop.open(profile, poolID: poolID, environmentID: environment, background: background, managed: managed)
        }
    }
}

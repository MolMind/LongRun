import AppKit
import Darwin
import Foundation
import LongRunCore

package struct WindowRequest: Codable, Sendable {
    let id: UUID
    let owner: String
    let account: String
    package let poolID: UUID?
    package let environmentID: UUID?
    let guardIndex: UUID?
    let background: Bool?
    let created: Date

    package var profile: Profile { Profile(id: id, owner: owner, account: account, name: "") }
    package static func consume(_ profile: ProfileHome) throws -> Self {
        let file = profile.folder.appending(path: "open.json")
        guard !profile.test, let value = try PrivateFiles.read(Self.self, from: file),
            value.id == profile.id, (0...45).contains(Date().timeIntervalSince(value.created))
        else {
            throw CodexIssue.ownership
        }
        try FileManager.default.removeItem(at: file)
        return value
    }
}

@MainActor package enum Desktop {
    // Require the previous backend's locks as well as the absence of a
    // renderer. A socket can disappear before a host has flushed its state.
    static func idle(_ runtime: ProfileHome) throws -> Bool {
        guard try !hasWindow(runtime.window), try Endpoint.current(runtime) == nil else { return false }
        do {
            let owner = try FileLease(runtime.lock)
            let instance = try FileLease(runtime.instanceLock)
            return withExtendedLifetime((owner, instance)) { true }
        } catch StorageError.busy { return false }
    }

    package static func running(_ id: UUID) -> Endpoint? {
        guard let profile = try? ProfileHome(id: id, createIfMissing: false) else { return nil }
        if let e = try? Endpoint.current(profile), !e.isNative, let app = application(e),
           let runtime = try? profile.runtime(for: e),
           (try? dataDirectory(app.processIdentifier)) == runtime.window.path { return e }
        guard let e = try? PrivateFiles.read(Endpoint.self, from: profile.nativeFile),
              e.isNative, let app = application(e), let runtime = try? profile.runtime(for: e),
              (try? dataDirectory(app.processIdentifier)) == runtime.window.path else { return nil }
        return e
    }

    static func application(_ endpoint: Endpoint) -> NSRunningApplication? {
        guard let pid = endpoint.desktop, let started = endpoint.launched,
            let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
            app.bundleIdentifier == Installation.bundleID,
            let path = app.bundleURL?.standardizedFileURL.path,
            ["/Applications/ChatGPT.app", "/Applications/Codex.app"].contains(path),
            let time = app.launchDate, abs(time.timeIntervalSince(started)) < 0.001
        else { return nil }
        return app
    }

    package static func activate(_ id: UUID) throws {
        guard let endpoint = running(id), let app = application(endpoint) else { throw CodexIssue.ownership }
        if !app.isActive { _ = app.activate(options: []) }
    }

    /// Stop only an isolated Codex instance that LongRun can prove it owns.
    package static func stop(_ id: UUID) async throws {
        guard let endpoint = running(id), let app = application(endpoint),
              let account = try? ProfileHome(id: id, createIfMissing: false),
              let runtime = try? account.runtime(for: endpoint),
              try dataDirectory(app.processIdentifier) == runtime.window.path
        else { throw CodexIssue.ownership }
        guard app.terminate() else { throw CodexIssue.ownership }
        for _ in 0..<80 where !app.isTerminated {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard app.isTerminated else { throw CodexIssue.timeout }
        if endpoint.isNative {
            if try PrivateFiles.read(Endpoint.self, from: account.nativeFile) == endpoint {
                try FileManager.default.removeItem(at: account.nativeFile)
            }
        } else {
            for _ in 0..<120 {
                if !endpoint.validSocket(), try idle(runtime) { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw CodexIssue.instanceBusy
        }
    }

    package static func open(_ account: Profile, poolID: UUID?, environmentID: UUID? = nil, background: Bool = false, managed: Bool = false)
        async throws -> Endpoint
    {
        guard account.source == nil, running(account.id) == nil else { throw CodexIssue.ownership }
        let profile = try ProfileHome(id: account.id, createIfMissing: false)
        if !managed {
            let runtime = try environmentID.map { try ProfileHome(instance: $0, account: profile) } ?? profile
            return try await startNative(runtime, poolID: poolID, environmentID: environmentID, background: background)
        }
        let request = WindowRequest(
            id: account.id, owner: account.owner, account: account.account,
            poolID: poolID, environmentID: environmentID, guardIndex: managed ? environmentID : nil, background: background, created: Date())
        let file = profile.folder.appending(path: "open.json")
        try PrivateFiles.store(request, at: file)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let exe = Bundle.main.executableURL else { throw CodexIssue.missing }
        let helper = exe.deletingLastPathComponent().appending(path: "LongRunHost")
        let proc = Process()
        proc.executableURL = helper
        proc.arguments = ["--profile", account.id.uuidString]
        proc.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        for key in [
            "LONGRUN_RELAY_URL", "LONGRUN_RELAY_API_URL", "LONGRUN_RELAY_TENANT", "LONGRUN_RELAY_TOKEN",
            "LONGRUN_RELAY_CREATE_INVITE", "LONGRUN_RELAY_INVITE_SCOPES",
        ] {
            if let value = ProcessInfo.processInfo.environment[key] { proc.environment?[key] = value }
        }
        proc.currentDirectoryURL = profile.work
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
        for _ in 0..<600 {
            if let endpoint = running(account.id) {
                guard !endpoint.isNative, endpoint.environmentID == environmentID,
                      endpoint.poolID == poolID else { throw CodexIssue.ownership }
                return endpoint
            }
            if !proc.isRunning {
                switch proc.terminationStatus {
                case 3: throw CodexIssue.identity
                case 4: throw CodexIssue.quota
                case 5: throw CodexIssue.model
                case 6: throw CodexIssue.login
                case 7: throw CodexIssue.unsupported
                default: throw CodexIssue.isolated
                }
            }
            do { try await Task.sleep(for: .milliseconds(150)) }
            catch { throw proc.isRunning ? CodexIssue.rollbackUncertain : error }
        }
        throw proc.isRunning ? CodexIssue.rollbackUncertain : CodexIssue.timeout
    }

    /// Invoked only by the separate host, which remains alive if LongRun quits.
    package static func run(profile: ProfileHome, request: WindowRequest?) async throws {
        guard (profile.test && request == nil) || (!profile.test && request?.id == profile.id) else {
            throw CodexIssue.ownership
        }
        let install = try Installation()
        let profile = try request?.guardIndex.map { try ProfileHome(instance: $0, account: profile, create: false) } ?? profile
        guard try !hasWindow(profile.window) else { throw CodexIssue.instanceBusy }
        let backend = try Backend(profile, installation: install, guardIndex: request?.guardIndex)
        do {
            try await backend.ready()
            let check = try CodexConnection(profile, endpoint: backend.endpoint)
            try await check.connect()
            do {
                defer { check.close() }
                if let request {
                    let reading = try await check.check(request.profile, requireModel: true)
                    guard reading.usable(at: Date(), for: request.account) else { throw CodexIssue.quota }
                } else {
                    guard try await check.isSignedOut() else { throw CodexIssue.isolated }
                }
            }
            let relay = try Relay(endpoint: backend.endpoint, workspace: backend.workspace)
            defer { relay.stop() }
            let url = try await relay.start()
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            config.activates = !profile.test && request?.background != true
            config.hides = profile.test
            config.addsToRecentItems = false
            config.promptsUserIfNeeded = false
            var env = profile.environment
            if let workspace = backend.workspace { env.merge(workspace.desktopEnvironment) { _, shared in shared } }
            env["CODEX_APP_SERVER_WS_URL"] = url.absoluteString
            env["CODEX_APP_SERVER_USE_LOCAL_DAEMON"] = "0"
            env["OPENAI_API_KEY"] = ""
            env["CHATGPT_API_KEY"] = ""
            config.environment = env
            config.arguments = ["--user-data-dir=" + profile.window.path]
            if profile.test {
                config.arguments += ["--disable-background-networking", "--disable-component-update", "--disable-sync"]
            }

            let previous = Set(
                NSRunningApplication.runningApplications(withBundleIdentifier: Installation.bundleID).map(
                    \.processIdentifier))
            // A hidden test instance can still take focus. Recheck by bundle ID
            // immediately before opening, even when the shell probe was bypassed.
            guard !profile.test || previous.isEmpty else { throw CodexIssue.isolated }
            let earliest = Date()
            let app = try await NSWorkspace.shared.openApplication(at: install.app, configuration: config)
            guard !previous.contains(app.processIdentifier),
                app.bundleURL?.standardizedFileURL == install.app.standardizedFileURL,
                let started = app.launchDate, started >= earliest - 2,
                try dataDirectory(app.processIdentifier) == profile.window.path
            else { throw CodexIssue.ownership }
            // Keep the Codex GUI outside the host/controller process group so
            // quitting LongRun never closes a guarded client window.
            _ = setpgid(app.processIdentifier, app.processIdentifier)

            var didConnect = false
            for _ in 0..<150 {
                if relay.connected { didConnect = true; break }
                if app.isTerminated || !backend.running { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            if profile.test {
                // Only the new, unauthenticated probe instance may be closed by LongRun.
                let tookFocus = app.isActive
                let isolated =
                    (try? FileManager.default.contentsOfDirectory(atPath: profile.window.path).isEmpty) == false
                if !app.isTerminated { app.terminate() }
                for _ in 0..<80 where !app.isTerminated { try await Task.sleep(for: .milliseconds(100)) }
                guard app.isTerminated, didConnect, isolated, !tookFocus,
                    NSRunningApplication.runningApplications(withBundleIdentifier: Installation.bundleID).isEmpty
                else { throw CodexIssue.isolated }
            } else {
                if didConnect, !app.isTerminated {
                    try backend.attach(
                        desktop: app.processIdentifier, launched: started, poolID: request?.poolID,
                        environmentID: request?.environmentID)
                }
                var crossDevice: MacPairingService?
                var projection: RelayProjectionCache?
                var nextProjection = Date.distantPast
                if didConnect, !app.isTerminated, request != nil,
                    let relayConfiguration = RelayConfiguration.fromEnvironment(),
                    let identity = try? HostRelayIdentity.load()
                {
                    let service = MacPairingService(configuration: relayConfiguration, identity: identity)
                    let cache = RelayProjectionCache()
                    service.provideSync = { _ in cache.payload() }
                    do {
                        try await service.start()
                        if ProcessInfo.processInfo.environment["LONGRUN_RELAY_CREATE_INVITE"] == "1" {
                            let scopes =
                                ProcessInfo.processInfo.environment["LONGRUN_RELAY_INVITE_SCOPES"]?.split(
                                    separator: ","
                                )
                                .map(String.init)
                                ?? ["session.read", "account.catalog", "pool.read"]
                            let invitation = try await service.createInvitation(scopes: scopes)
                            let code = try service.code(for: invitation)
                            try PrivateFiles.write(
                                Data(code.utf8), to: profile.folder.appending(path: "relay-invite.txt"))
                        }
                        crossDevice = service
                        projection = cache
                    } catch {
                        service.stop()
                        print("LongRun Relay unavailable, Codex continues locally")
                    }
                }
                defer { crossDevice?.stop() }
                while !app.isTerminated && backend.running {
                    if let crossDevice, let projection, let request, Date() >= nextProjection {
                        nextProjection = Date().addingTimeInterval(8)
                        if let hostEndpoint = try? Endpoint.current(profile),
                            let channel = try? CodexConnection(profile, endpoint: hostEndpoint)
                        {
                            do {
                                try await channel.connect()
                                let threads = try await channel.observe(request.profile, receipts: [:])
                                let reading = try? await channel.check(request.profile)
                                projection.update(
                                    profile: request.profile, endpoint: hostEndpoint, threads: threads,
                                    reading: reading)
                                await crossDevice.publishSnapshot(payload: projection.payload())
                            } catch {
                                // A transient read failure leaves the last verified projection in place.
                            }
                            channel.close()
                        }
                        _ = crossDevice
                    }
                    try await Task.sleep(for: .seconds(1))
                }
                if !didConnect { throw CodexIssue.isolated }
            }
            await backend.stop()
        } catch {
            await backend.stop()
            throw error
        }
    }
}

extension Desktop {
    static func hasWindow(_ directory: URL) throws -> Bool {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: Installation.bundleID) where !app.isTerminated {
            if try dataDirectory(app.processIdentifier) == directory.path { return true }
        }
        return false
    }

    static func startNative(_ runtime: ProfileHome, poolID: UUID?, environmentID: UUID?, background: Bool) async throws -> Endpoint {
        let lease = try FileLease(runtime.lock)
        let instance = try FileLease(runtime.instanceLock)
        defer { withExtendedLifetime((lease, instance)) {} }
        guard !runtime.test, try !hasWindow(runtime.window), try Endpoint.current(runtime) == nil,
              running(runtime.id) == nil else { throw CodexIssue.instanceBusy }
        try runtime.configure()
        let app = try Installation.signedApp()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = !background
        config.addsToRecentItems = false
        config.promptsUserIfNeeded = false
        var env = runtime.environment
        env["OPENAI_API_KEY"] = ""
        env["CHATGPT_API_KEY"] = ""
        config.environment = env
        config.arguments = ["--user-data-dir=" + runtime.window.path]
        let previous = Set(NSRunningApplication.runningApplications(withBundleIdentifier: Installation.bundleID).map(\.processIdentifier))
        let before = Date()
        let launched = try await NSWorkspace.shared.openApplication(at: app, configuration: config)
        guard let started = launched.launchDate, started >= before - 2, !launched.isTerminated,
              !previous.contains(launched.processIdentifier), launched.bundleURL?.standardizedFileURL == app.standardizedFileURL,
              try dataDirectory(launched.processIdentifier) == runtime.window.path else { throw CodexIssue.ownership }
        let identity = Endpoint(instance: UUID(), pid: 0, socketID: UUID(), desktop: launched.processIdentifier,
                                launched: started, poolID: poolID, environmentID: environmentID, codexHome: runtime.home.path)
        try PrivateFiles.store(identity, at: runtime.nativeFile)
        return identity
    }
}

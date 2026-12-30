import AppKit
import Darwin
import LongRunCore

extension Desktop {
    // Read only argv. A custom Electron data directory identifies a separate
    // installation context even if its LongRun endpoint has already expired.
    package static func defaultDirectory(_ pid: pid_t) throws -> Bool {
        try dataDirectory(pid) == nil
    }

    static func dataDirectory(_ pid: pid_t) throws -> String? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = Int(sysconf(_SC_ARG_MAX))
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > 4 else { throw CodexIssue.mainWindow }
        let count = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard count > 0, let end = bytes[4..<size].firstIndex(of: 0),
              let first = bytes[end..<size].firstIndex(where: { $0 != 0 }) else { throw CodexIssue.mainWindow }
        var start = first
        var directory: String?
        var takeNext = false
        for _ in 0..<count {
            guard start < size, let stop = bytes[start..<size].firstIndex(of: 0) else { throw CodexIssue.mainWindow }
            let arg = String(decoding: bytes[start..<stop], as: UTF8.self)
            if takeNext || arg.hasPrefix("--user-data-dir=") {
                let path = takeNext ? arg : String(arg.dropFirst("--user-data-dir=".count))
                guard path.hasPrefix("/"), directory == nil else { throw CodexIssue.mainWindow }
                directory = path
                takeNext = false
            } else if arg == "--user-data-dir" { takeNext = true }
            start = stop + 1
        }
        guard !takeNext else { throw CodexIssue.mainWindow }
        return directory
    }

    package static func mainApplication() throws -> NSRunningApplication? {
        let app = try Installation.signedApp().standardizedFileURL
        let matches = try NSRunningApplication.runningApplications(withBundleIdentifier: Installation.bundleID).filter {
            guard !$0.isTerminated, $0.bundleURL?.standardizedFileURL == app else { return false }
            return try defaultDirectory($0.processIdentifier)
        }
        guard matches.count <= 1 else { throw CodexIssue.mainWindow }
        return matches.first
    }

    private static var mainFile: URL { PrivateFiles.root.appending(path: "main-session.json") }

    package static func mainEndpoint() -> Endpoint? {
        guard let endpoint = try? PrivateFiles.read(Endpoint.self, from: mainFile),
              !endpoint.isNative, endpoint.poolID == nil, endpoint.environmentID == nil,
              endpoint.validSocket(), let app = application(endpoint),
              (try? defaultDirectory(app.processIdentifier)) == true else { return nil }
        return endpoint
    }

    static func mainIdle() throws -> Bool {
        guard try mainApplication() == nil, mainEndpoint() == nil else { return false }
        do {
            let lease = try FileLease(mainFile.appendingPathExtension("lock"))
            return withExtendedLifetime(lease) { true }
        } catch StorageError.busy { return false }
    }

    /// On quit the renderer, socket and host lease disappear at different
    /// times. Never replace a live unmanaged client on an automatic retry.
    package static func waitForMainExit() async throws {
        for _ in 0..<30 {
            if try mainIdle() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard try mainIdle() else { throw CodexIssue.instanceBusy }
    }

    package static func showMain() async throws {
        if let main = try mainApplication() {
            // A denied foreground request says nothing about process ownership.
            if !main.isActive { _ = main.activate(options: []) }
            return
        }
        guard try mainIdle() else { throw CodexIssue.instanceBusy }
        let app = try Installation.signedApp()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = true
        let launched = try await NSWorkspace.shared.openApplication(at: app, configuration: config)
        guard try mainApplication()?.processIdentifier == launched.processIdentifier else { throw CodexIssue.mainWindow }
    }

    static func startControlledMain(background: Bool = false) async throws {
        guard try mainApplication() == nil else { throw CodexIssue.mainChanged }
        guard let exe = Bundle.main.executableURL else { throw CodexIssue.missing }
        let host = Process()
        host.executableURL = exe.deletingLastPathComponent().appending(path: "LongRunHost")
        host.arguments = [background ? "--main-window-background" : "--main-window"]
        host.standardInput = FileHandle.nullDevice
        host.standardOutput = FileHandle.nullDevice
        host.standardError = FileHandle.nullDevice
        try host.run()
        for _ in 0..<300 {
            if mainEndpoint() != nil { return }
            if !host.isRunning {
                if host.terminationStatus == 7 { throw CodexIssue.unsupported }
                break
            }
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { throw host.isRunning ? CodexIssue.rollbackUncertain : error }
        }
        throw host.isRunning ? CodexIssue.rollbackUncertain : CodexIssue.mainControl
    }

    static func closeMain(_ expected: NSRunningApplication?) async throws {
        guard try mainApplication() == expected else { throw CodexIssue.mainChanged }
        if let main = expected {
            guard !main.isTerminated, main.terminate() else { throw CodexIssue.ownership }
            for _ in 0..<150 where !main.isTerminated { try await Task.sleep(for: .milliseconds(100)) }
            guard main.isTerminated else { throw CodexIssue.mainWindow }
        }
        // A stale PID is never sufficient authority to signal a process.
        // Only retire metadata after the host releases its lifetime lease.
        let lock = mainFile.appendingPathExtension("lock")
        for _ in 0..<120 {
            if let lease = try? FileLease(lock) {
                defer { withExtendedLifetime(lease) {} }
                guard try mainApplication() == nil else { throw CodexIssue.mainChanged }
                if let stale = try PrivateFiles.read(Endpoint.self, from: mainFile) {
                    guard !stale.validSocket(), application(stale) == nil else { throw CodexIssue.mainControl }
                    try FileManager.default.removeItem(at: mainFile)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CodexIssue.mainControl
    }

    package static func hostMain(background: Bool = false) async throws {
        let lease = try FileLease(mainFile.appendingPathExtension("lock"))
        defer { withExtendedLifetime(lease) {} }
        let install = try Installation()
        guard try mainApplication() == nil else { throw CodexIssue.mainWindow }
        let user = FileManager.default.homeDirectoryForCurrentUser
        let defaultHome = user.appending(path: ".codex")
        let workspace = GuardWorkspace(profile: nil, dailyHome: defaultHome)
        let socketID = UUID()
        let dir = Endpoint.socketRoot(socketID)
        try PrivateFiles.directory(dir)
        let server = Process()
        server.executableURL = install.cli
        server.arguments = [
            "app-server", "--listen", "unix://" + dir.appending(path: "control").path,
        ]
        server.currentDirectoryURL = user
        server.environment = ["HOME": user.path, "CODEX_HOME": workspace.home.path,
                              "LANG": "en_US.UTF-8",
                              "TMPDIR": URL.temporaryDirectory.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"]
        try workspace.configure(server)
        server.standardInput = FileHandle.nullDevice
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        defer {
            if server.isRunning { server.terminate() }
            try? FileManager.default.removeItem(at: dir)
        }
        try server.run()
        var endpoint = Endpoint(instance: UUID(), pid: server.processIdentifier, socketID: socketID,
                                codexHome: workspace.home.path)
        for _ in 0..<100 where server.isRunning && !endpoint.validSocket() {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard endpoint.validSocket(), try mainApplication() == nil else { throw CodexIssue.mainControl }
        let relay = try Relay(endpoint: endpoint, workspace: workspace)
        defer { relay.stop() }
        let url = try await relay.start()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = !background
        // Electron reads local projects, ordering and sidebar preferences from
        // this directory independently of the server's thread index.
        var environment = workspace.desktopEnvironment
        environment["CODEX_APP_SERVER_WS_URL"] = url.absoluteString
        environment["CODEX_APP_SERVER_USE_LOCAL_DAEMON"] = "0"
        config.environment = environment
        let before = Date()
        let app = try await NSWorkspace.shared.openApplication(at: install.app, configuration: config)
        guard let started = app.launchDate, started >= before - 2,
              try mainApplication()?.processIdentifier == app.processIdentifier else { throw CodexIssue.mainWindow }
        // The main Codex GUI must remain alive when LongRun exits.
        _ = setpgid(app.processIdentifier, app.processIdentifier)
        for _ in 0..<150 where !relay.connected && !app.isTerminated && server.isRunning {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard relay.connected else { throw CodexIssue.mainControl }
        endpoint.desktop = app.processIdentifier
        endpoint.launched = started
        try PrivateFiles.store(endpoint, at: mainFile)
        defer { try? FileManager.default.removeItem(at: mainFile) }
        while server.isRunning && !app.isTerminated { try await Task.sleep(for: .seconds(1)) }
    }
}

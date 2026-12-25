import AppKit
import Darwin
import LongRunCore

extension Desktop {
    // Read only argv. A custom Electron data directory identifies a separate
    // installation context even if its LongRun endpoint has already expired.
    package static func defaultDirectory(_ pid: pid_t) throws -> Bool {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = Int(sysconf(_SC_ARG_MAX))
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > 4 else { throw CodexIssue.mainWindow }
        let count = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard count > 0, let end = bytes[4..<size].firstIndex(of: 0),
              let first = bytes[end..<size].firstIndex(where: { $0 != 0 }) else { throw CodexIssue.mainWindow }
        var start = first
        for _ in 0..<count {
            guard start < size, let stop = bytes[start..<size].firstIndex(of: 0) else { throw CodexIssue.mainWindow }
            let arg = String(decoding: bytes[start..<stop], as: UTF8.self)
            if arg == "--user-data-dir" || arg.hasPrefix("--user-data-dir=") { return false }
            start = stop + 1
        }
        return true
    }

    package static func mainApplication() throws -> NSRunningApplication? {
        let app = try Installation().app.standardizedFileURL
        let matches = try NSRunningApplication.runningApplications(withBundleIdentifier: Installation.bundleID).filter {
            guard !$0.isTerminated, $0.bundleURL?.standardizedFileURL == app else { return false }
            return try defaultDirectory($0.processIdentifier)
        }
        // A managed main window can coexist with renderer or helper processes
        // that expose the same bundle identifier. Prefer the desktop process
        // recorded by LongRun before treating the remaining candidates as an
        // ambiguous user-launched window.
        if matches.count > 1,
           let managed = try? PrivateFiles.read(Endpoint.self, from: mainFile),
           let desktop = managed.desktop,
           let match = matches.first(where: { $0.processIdentifier == desktop }) {
            return match
        }
        guard matches.count <= 1 else { throw CodexIssue.mainWindow }
        return matches.first
    }

    private static var mainFile: URL { PrivateFiles.root.appending(path: "main-session.json") }

    package static func mainEndpoint() -> Endpoint? {
        guard let endpoint = try? PrivateFiles.read(Endpoint.self, from: mainFile),
              endpoint.validSocket(), application(endpoint) != nil else { return nil }
        return endpoint
    }

    package static func showMain(accountID: UUID? = nil) async throws {
        if let main = try mainApplication() {
            // A denied foreground request says nothing about process ownership.
            if !main.isActive { _ = main.activate(options: []) }
            return
        }
        guard let exe = Bundle.main.executableURL else { throw CodexIssue.missing }
        let host = Process()
        host.executableURL = exe.deletingLastPathComponent().appending(path: "LongRunHost")
        host.arguments = ["--main-window"] + (accountID.map { ["--account", $0.uuidString] } ?? [])
        host.standardInput = FileHandle.nullDevice
        host.standardOutput = FileHandle.nullDevice
        host.standardError = FileHandle.nullDevice
        try host.run()
        for _ in 0..<300 {
            if mainEndpoint() != nil { return }
            guard host.isRunning else { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CodexIssue.mainControl
    }

    package static func restartMain(accountID: UUID? = nil) async throws {
        if let accountID, Desktop.running(accountID) != nil {
            try await Desktop.stop(accountID)
        }
        if let main = try mainApplication() {
            guard main.terminate() else { throw CodexIssue.ownership }
            for _ in 0..<120 {
                if main.isTerminated && (try? mainApplication()) == nil && mainEndpoint() == nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard main.isTerminated, (try? mainApplication()) == nil else { throw CodexIssue.mainWindow }
        }
        for _ in 0..<300 where mainEndpoint() != nil || (try? PrivateFiles.read(Endpoint.self, from: mainFile)) != nil {
            try await Task.sleep(for: .milliseconds(100))
        }
        if mainEndpoint() == nil, let stale = try? PrivateFiles.read(Endpoint.self, from: mainFile) {
            // The renderer can exit before LongRunHost reaches its defer block.
            // The endpoint belongs to that managed host, so retire the stale
            // relay and file before starting the replacement window.
            _ = kill(stale.pid, SIGTERM)
            try? FileManager.default.removeItem(at: mainFile)
            try? FileManager.default.removeItem(at: Endpoint.socketRoot(stale.socketID))
        }
        guard mainEndpoint() == nil, (try? PrivateFiles.read(Endpoint.self, from: mainFile)) == nil else {
            throw CodexIssue.mainControl
        }
        try await showMain(accountID: accountID)
    }

    // Keep the default Electron window while selecting the account profile as
    // Codex's credential home. The helper lives until this particular app exits.
    package static func hostMain(accountID: UUID? = nil) async throws {
        let lease = try FileLease(mainFile.appendingPathExtension("lock"))
        defer { withExtendedLifetime(lease) {} }
        let install = try Installation()
        guard try mainApplication() == nil else { throw CodexIssue.mainWindow }
        let user = FileManager.default.homeDirectoryForCurrentUser
        let defaultHome = user.appending(path: ".codex")
        let profile = try accountID.map { try ProfileHome(id: $0, createIfMissing: false) }
        if let profile, Desktop.running(profile.id) != nil { throw CodexIssue.ownership }
        let home = profile?.home ?? defaultHome
        // Credentials and plugins belong to the selected account profile.
        // Codex projects, thread indexes and rollout paths remain in the
        // original main-window state database and are shared read/write.
        let socketID = UUID()
        let dir = Endpoint.socketRoot(socketID)
        try PrivateFiles.directory(dir)
        let server = Process()
        server.executableURL = install.cli
        server.arguments = [
            "app-server", "--listen", "unix://" + dir.appending(path: "control").path,
            "-c", "sqlite_home=\"" + defaultHome.path + "\"",
        ]
        server.currentDirectoryURL = user
        server.environment = ["HOME": user.path, "CODEX_HOME": home.path, "CODEX_SQLITE_HOME": defaultHome.path,
                              "LANG": "en_US.UTF-8",
                              "TMPDIR": URL.temporaryDirectory.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"]
        server.standardInput = FileHandle.nullDevice
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        defer {
            if server.isRunning { server.terminate() }
            try? FileManager.default.removeItem(at: dir)
        }
        try server.run()
        var endpoint = Endpoint(instance: UUID(), pid: server.processIdentifier, socketID: socketID,
                                codexHome: home.path)
        for _ in 0..<100 where server.isRunning && !endpoint.validSocket() {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard endpoint.validSocket(), try mainApplication() == nil else { throw CodexIssue.mainControl }
        let relay = try Relay(endpoint: endpoint)
        defer { relay.stop() }
        let url = try await relay.start()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        // The app-server owns the target account credentials. Keep the desktop
        // renderer on the main window's Codex home so its project and sidebar
        // state stay in the same presentation scope across account rotation.
        config.environment = ["CODEX_APP_SERVER_WS_URL": url.absoluteString, "CODEX_APP_SERVER_USE_LOCAL_DAEMON": "0",
                              "CODEX_HOME": defaultHome.path, "CODEX_SQLITE_HOME": defaultHome.path]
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

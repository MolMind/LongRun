import Foundation
import LongRunCore
import Security
import Darwin

package enum CodexIssue: Error, Equatable {
    case missing, unsupported, isolated, ownership, incompatible, disconnected, rejected, timeout, login, identity,
        quota, model, localLogin, invalidKey, keychain, mainIdentity, mainWindow, mainControl, mainChanged, mainInterrupted
    case relay(String)
    case accountProtocol, guardProtocol, credentialStore, credentialChanged, rollbackUncertain, instanceBusy
    package var message: String {
        switch self {
        case .missing: "未找到原版 Codex，请先安装。"
        case .unsupported: "无法验证 Codex 应用或内置工具的签名和版本信息。"
        case .accountProtocol: "当前 Codex 未通过账号接口检查，仍可打开原生主窗口。"
        case .guardProtocol: "当前 Codex 的自动续跑接口不可用，可继续使用账号管理和额度监控。"
        case .credentialStore: "无法确认当前实例的登录存储方式，未更改登录。"
        case .credentialChanged: "登录信息已变化，请核对当前账号后重试。"
        case .rollbackUncertain: "未能安全还原登录，请在 Codex 中核对当前账号。"
        case .instanceBusy: "此实例或账号正在其他窗口使用，请先返回原窗口。"
        case .isolated: "独立环境未就绪，请检查窗口和登录状态。"
        case .mainWindow: "无法唯一识别默认数据目录的 Codex 主窗口，请检查是否启动了多个主窗口。"
        case .mainControl: "当前主窗口没有实时控制连接，可监控额度。启用自动续跑需要重开主窗口。"
        case .mainChanged: "会话状态已变化，或有待处理的审批、输入或其他任务。请刷新会话后重试。"
        case .mainInterrupted: "上次切换结果尚未确认，已暂停自动续跑。请核对原窗口的账号、会话和输入队列，避免重复发送。"
        case .ownership: "无法确认窗口归属，未操作该窗口。"
        case .incompatible: "无法核对当前客户端提供的信息。"
        case .disconnected: "与独立服务的连接已断开。"
        case .rejected: "Codex 未接受此请求，请在原窗口核实。"
        case .timeout: "连接超时，请稍后重试。"
        case .login: "需要重新登录专用账号。"
        case .keychain: "系统钥匙串不可用，请解锁登录钥匙串后重试。"
        case .mainIdentity: "主窗口登录与所选账号或工作区不符，未启动守护。请核对后重试。"
        case .localLogin: "未找到本机 ChatGPT 登录，请先在 Codex 登录或使用网页授权。"
        case .invalidKey: "请提供有效的 OpenAI API 令牌，或仅含 API Key 的 JSON。"
        case .relay(let detail): "Relay 请求失败：\(detail)"
        case .identity: "登录身份有变，请核对专用账号。"
        case .quota: "尚未确认使用许可或可用额度。"
        case .model: "无法确认可用模型，未打开窗口。"
        }
    }
}

package struct Installation: Sendable {
    let revision: String
    package static let bundleID = "com.openai.codex"
    package let app: URL
    package let cli: URL

    // Full signature verification can read hundreds of megabytes. Concurrent
    // readers can share the check in progress, but never a completed result.
    // The main actor must remain available for live desktop RPC and relays.
    @MainActor private static var checking: Task<Installation, Error>?

    @MainActor static func checked() async throws -> Installation {
        try Task.checkCancellation()
        let result: Installation
        if let checking {
            result = try await checking.value
        } else {
            let task = Task.detached { try Installation() }
            checking = task
            defer { checking = nil }
            result = try await task.value
        }
        try Task.checkCancellation()
        guard try result.isCurrent() else { throw CodexIssue.unsupported }
        return result
    }

    func isCurrent() throws -> Bool {
        try Self.revision(at: app, cli: cli) == revision
    }

    static func signedApp() throws -> URL {
        let apps = ["/Applications/ChatGPT.app", "/Applications/Codex.app"]
        // Re-read metadata after an in-place updater replaces the bundle.
        guard let url = apps.map({ URL(fileURLWithPath: $0) }).first(where: {
            Self.metadata(at: $0)?["CFBundleIdentifier"] as? String == Self.bundleID
        }) else { throw CodexIssue.missing }
        try verify(url, identifier: bundleID)
        return url
    }

    package init() throws {
        app = try Self.signedApp()
        cli = app.appending(path: "Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
        revision = try Self.revision(at: app, cli: cli)
        try Self.verify(cli, identifier: "codex")
        guard try isCurrent() else { throw CodexIssue.unsupported }
    }

    static func revision(at app: URL, cli: URL) throws -> String {
        let build = try validateBuild(at: app)
        var entry = stat()
        guard lstat(cli.path, &entry) == 0, entry.st_mode & S_IFMT == S_IFREG else { throw CodexIssue.unsupported }
        return PrivateFiles.fingerprint(app.path, build, String(entry.st_dev), String(entry.st_ino), String(entry.st_size),
                                        String(entry.st_mtimespec.tv_sec), String(entry.st_mtimespec.tv_nsec),
                                        String(entry.st_ctimespec.tv_sec), String(entry.st_ctimespec.tv_nsec))
    }

    private static func metadata(at app: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: app.appending(path: "Contents/Info.plist")) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    static func validateBuild(at app: URL) throws -> String {
        guard let info = metadata(at: app), info["CFBundleIdentifier"] as? String == bundleID,
              let version = info["CFBundleShortVersionString"] as? String,
              let build = info["CFBundleVersion"] as? String,
              [version, build].allSatisfy({ !$0.isEmpty && $0.count <= 80 && !$0.contains(where: { $0.isWhitespace || $0.isNewline }) })
        else { throw CodexIssue.unsupported }
        return PrivateFiles.fingerprint(version, build)
    }

    private static func verify(_ url: URL, identifier: String) throws {
        let rule =
            "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"2DC432GLL2\""
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: 0)
        guard SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess, let code,
            SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess, let requirement,
            SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSDoNotValidateResources), requirement)
                == errSecSuccess
        else {
            throw CodexIssue.unsupported
        }
    }
}

package struct ProfileHome: Sendable {
    package let id: UUID
    package let folder: URL
    package let home: URL
    package let window: URL
    package let work: URL
    package let system: URL
    package let temp: URL
    package let test: Bool
    package var lock: URL { folder.appending(path: "owner.lock") }
    package var endpoint: URL { folder.appending(path: "session.json") }

    package init(id: UUID, testingIn testRoot: URL? = nil, createIfMissing: Bool = true) throws {
        self.id = id
        test = testRoot != nil
        if let testRoot {
            let temp = URL.temporaryDirectory.resolvingSymlinksInPath().path
            guard testRoot.resolvingSymlinksInPath().path.hasPrefix(temp + "/") else { throw CodexIssue.isolated }
        }
        func directory(_ url: URL) throws -> URL {
            try PrivateFiles.directory(url, createIfMissing: createIfMissing)
        }
        let root = try directory(testRoot ?? PrivateFiles.root)
        let profiles = try directory(root.appending(path: "Profiles"))
        folder = try directory(profiles.appending(path: id.uuidString))
        home = try directory(folder.appending(path: "Codex"))
        window = try directory(folder.appending(path: "Desktop"))
        work = try directory(folder.appending(path: "Workspace"))
        system = try directory(folder.appending(path: "User"))
        temp = try directory(folder.appending(path: "Temp"))
    }

    // Keep the account's owner lock and endpoint location for compatibility
    // with existing journals. All client data lives with the stable instance.
    init(instance id: UUID, account: ProfileHome, create: Bool = true) throws {
        self.id = account.id
        test = account.test
        folder = account.folder
        func directory(_ url: URL) throws -> URL {
            try PrivateFiles.directory(url, createIfMissing: create)
        }
        let root = folder.deletingLastPathComponent().deletingLastPathComponent()
        let instances = try directory(root.appending(path: "Instances"))
        let instance = try directory(instances.appending(path: id.uuidString))
        // Keep the original pool index in place, including older rollout paths.
        let indexes = try directory(root.appending(path: "GuardIndexes"))
        home = try directory(indexes.appending(path: id.uuidString))
        window = try directory(instance.appending(path: "Desktop"))
        work = try directory(instance.appending(path: "Workspace"))
        system = try directory(instance.appending(path: "User"))
        temp = try directory(instance.appending(path: "Temp"))
    }

    func runtime(for endpoint: Endpoint) throws -> ProfileHome {
        guard let path = endpoint.codexHome, path != home.path else { return self }
        guard let id = endpoint.environmentID else { throw CodexIssue.ownership }
        let runtime = try ProfileHome(instance: id, account: self, create: false)
        guard runtime.home.path == path else { throw CodexIssue.ownership }
        return runtime
    }

    var nativeFile: URL { folder.appending(path: "native.json") }
    var instanceLock: URL { window.deletingLastPathComponent().appending(path: "instance.lock") }

    package var environment: [String: String] {
        [
            // Keep the local callback, loopback relay and test provider on this Mac.
            "NO_PROXY": "localhost,127.0.0.1,::1", "no_proxy": "localhost,127.0.0.1,::1",
            "HOME": system.path, "CFFIXED_USER_HOME": system.path, "TMPDIR": temp.path + "/",
            "LANG": "en_US.UTF-8", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin",
            "CODEX_HOME": home.path, "CODEX_ELECTRON_USER_DATA_PATH": window.path,
        ]
    }

    package var store: String { test ? "file" : "keyring" }

    func configure() throws {
        try configureKeychainBridge()
        let config = home.appending(path: "config.toml")
        var info = stat()
        if lstat(config.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { throw CodexIssue.isolated }
        } else if errno == ENOENT {
            let content = """
                cli_auth_credentials_store = "\(store)"
                [analytics]
                enabled = false
                [feedback]
                enabled = false
                """
            try PrivateFiles.write(Data(content.utf8), to: config)
        } else {
            throw CodexIssue.isolated
        }
    }

    /// The keyring backend asks macOS for the default keychain relative to
    /// HOME. The isolated HOME has no login.keychain-db, even though the
    /// process still runs as the same macOS user. Link only that system-owned
    /// keychain directory into the isolated HOME. Codex data stays under the
    /// profile's explicit CODEX_HOME and desktop paths.
    private func configureKeychainBridge() throws {
        guard !test else { return }
        let realKeychains = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Keychains", directoryHint: .isDirectory)
        var keychainInfo = stat()
        guard lstat(realKeychains.path, &keychainInfo) == 0,
              (keychainInfo.st_mode & S_IFMT) == S_IFDIR,
              keychainInfo.st_uid == getuid()
        else { throw CodexIssue.isolated }

        let library = system.appending(path: "Library", directoryHint: .isDirectory)
        try PrivateFiles.directory(library)
        let link = library.appending(path: "Keychains", directoryHint: .isDirectory)
        var linkInfo = stat()
        if lstat(link.path, &linkInfo) == 0 {
            guard (linkInfo.st_mode & S_IFMT) == S_IFLNK,
                  link.resolvingSymlinksInPath().path == realKeychains.resolvingSymlinksInPath().path
            else { throw CodexIssue.isolated }
            return
        }
        guard errno == ENOENT, symlink(realKeychains.path, link.path) == 0 else {
            throw CodexIssue.isolated
        }
    }
}

package struct Endpoint: Codable, Sendable, Equatable {
    package let instance: UUID
    package let pid: Int32
    package let socketID: UUID
    package var desktop: Int32?
    package var launched: Date?
    package var poolID: UUID?
    package var environmentID: UUID?
    package var codexHome: String?
    // A native desktop is discoverable and activatable but has no RPC rights.
    package var isNative: Bool { pid == 0 }
    package var socket: URL { Self.socketRoot(socketID).appending(path: "control") }

    package init(
        instance: UUID, pid: Int32, socketID: UUID, desktop: Int32? = nil, launched: Date? = nil,
        poolID: UUID? = nil, environmentID: UUID? = nil, codexHome: String? = nil
    ) {
        self.instance = instance
        self.pid = pid
        self.socketID = socketID
        self.desktop = desktop
        self.launched = launched
        self.poolID = poolID
        self.environmentID = environmentID
        self.codexHome = codexHome
    }

    private enum CodingKeys: String, CodingKey {
        case instance, pid, socketID, desktop, launched, poolID, environmentID, codexHome
    }

    package init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        instance = try data.decode(UUID.self, forKey: .instance)
        pid = try data.decode(Int32.self, forKey: .pid)
        socketID = try data.decode(UUID.self, forKey: .socketID)
        desktop = try data.decodeIfPresent(Int32.self, forKey: .desktop)
        launched = try data.decodeIfPresent(Date.self, forKey: .launched)
        poolID = try data.decodeIfPresent(UUID.self, forKey: .poolID)
        environmentID = try data.decodeIfPresent(UUID.self, forKey: .environmentID)
        codexHome = try data.decodeIfPresent(String.self, forKey: .codexHome)
    }

    package func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode(instance, forKey: .instance)
        try data.encode(pid, forKey: .pid)
        try data.encode(socketID, forKey: .socketID)
        try data.encodeIfPresent(desktop, forKey: .desktop)
        try data.encodeIfPresent(launched, forKey: .launched)
        try data.encodeIfPresent(poolID, forKey: .poolID)
        try data.encodeIfPresent(environmentID, forKey: .environmentID)
        try data.encodeIfPresent(codexHome, forKey: .codexHome)
    }

    static func socketRoot(_ id: UUID) -> URL {
        URL(fileURLWithPath: "/private/tmp/longrun-\(id.uuidString)", isDirectory: true)
    }

    package func validSocket() -> Bool {
        guard pid > 1 else { return false }
        var parent = stat(), file = stat(), peerFolder = stat()
        let actual = socket.resolvingSymlinksInPath()
        let base = actual.deletingLastPathComponent().path
        let expected = "/tmp/codex-daemon-\(getuid())"
        guard
            base == socket.deletingLastPathComponent().resolvingSymlinksInPath().path
                || base == expected || base == "/private" + expected
        else { return false }
        guard lstat(base, &peerFolder) == 0, peerFolder.st_mode & S_IFMT == S_IFDIR,
            peerFolder.st_uid == getuid(), peerFolder.st_mode & 0o077 == 0
        else { return false }
        return lstat(socket.deletingLastPathComponent().path, &parent) == 0
            && parent.st_mode & S_IFMT == S_IFDIR && parent.st_uid == getuid() && parent.st_mode & 0o077 == 0
            && lstat(actual.path, &file) == 0 && file.st_mode & S_IFMT == S_IFSOCK
            && file.st_uid == getuid() && file.st_mode & 0o077 == 0 && kill(pid, 0) == 0
    }

    package static func current(_ profile: ProfileHome) throws -> Self? {
        guard let e = try PrivateFiles.read(Self.self, from: profile.endpoint), e.validSocket() else { return nil }
        return e
    }
}

@MainActor package final class Backend {
    let process: Process
    let stream: Stdio?
    let workspace: GuardWorkspace?
    private var lease: FileLease?
    private var instanceLease: FileLease?
    package let profile: ProfileHome
    package private(set) var endpoint: Endpoint
    package var running: Bool { process.isRunning }

    package init(_ profile: ProfileHome, installation: Installation, standby: Bool = false, apiKey: Bool = false, guardIndex: UUID? = nil) throws {
        guard !apiKey || standby else { throw CodexIssue.ownership }
        self.profile = profile
        lease = try FileLease(profile.lock)
        if !standby { instanceLease = try FileLease(profile.instanceLock) }
        if let previous = try PrivateFiles.read(Endpoint.self, from: profile.endpoint),
            kill(previous.pid, 0) == 0 || previous.desktop.map({ kill($0, 0) == 0 }) == true
        {
            throw CodexIssue.ownership
        }
        try profile.configure()
        let socketID = UUID()
        let dir = Endpoint.socketRoot(socketID)
        if !standby { try PrivateFiles.directory(dir) }
        let proc = Process()
        process = proc
        proc.executableURL = installation.cli
        proc.environment = profile.environment
        proc.currentDirectoryURL = profile.work
        proc.arguments = [
            "app-server", "--listen", standby ? "stdio://" : "unix://" + dir.appending(path: "control").path,
            "-c", "cli_auth_credentials_store=\"\(profile.store)\"", "--forced-login-method", apiKey ? "api" : "chatgpt",
        ]
        workspace = try guardIndex.map { try GuardWorkspace(profile: profile, pool: $0) }
        try workspace?.configure(proc)
        if standby {
            stream = Stdio(configure: proc)
        } else {
            stream = nil
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
        }
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            // The managed app-server must survive the LongRun controller and
            // its host helper. Give it an independent process group before
            // the desktop client attaches to the socket.
            _ = setpgid(proc.processIdentifier, proc.processIdentifier)
            endpoint = Endpoint(instance: UUID(), pid: proc.processIdentifier, socketID: socketID,
                                codexHome: guardIndex == nil || standby ? nil : profile.home.path)
            try PrivateFiles.store(endpoint, at: profile.endpoint)
        } catch {
            if proc.isRunning { proc.terminate() }
            if !standby { try? FileManager.default.removeItem(at: dir) }
            throw error
        }
    }

    package func ready() async throws {
        for _ in 0..<120 {
            guard running else { throw CodexIssue.disconnected }
            if stream != nil || endpoint.validSocket() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CodexIssue.timeout
    }

    package func attach(desktop: Int32, launched: Date, poolID: UUID?, environmentID: UUID? = nil) throws {
        endpoint.desktop = desktop
        endpoint.launched = launched
        endpoint.poolID = poolID
        endpoint.environmentID = environmentID
        try PrivateFiles.store(endpoint, at: profile.endpoint)
    }

    package func stop() async {
        if let stream {
            stream.end()
            for _ in 0..<20 where running && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(25)) }
        }
        if running { process.terminate() }
        if running {
            await Task.detached { [process] in
                for _ in 0..<60 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            }.value
        }
        if !running, let latest = try? PrivateFiles.read(Endpoint.self, from: profile.endpoint), latest == endpoint {
            try? FileManager.default.removeItem(at: profile.endpoint)
            if stream == nil { try? FileManager.default.removeItem(at: endpoint.socket.deletingLastPathComponent()) }
        }
        instanceLease = nil
        lease = nil
    }
}

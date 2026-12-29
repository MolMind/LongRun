import Darwin
import Foundation
import LongRunCore

/// The desktop owns one project list per workspace. Its app-server keeps the
/// selected account's credential and tool home, but uses the workspace index.
struct GuardWorkspace: Sendable {
    let index: URL
    let home: URL
    let profiles: URL
    let daily: Bool

    init(profile: ProfileHome?, dailyHome: URL) {
        index = dailyHome
        home = profile?.home ?? dailyHome
        profiles = profile?.folder.deletingLastPathComponent() ?? PrivateFiles.root.appending(path: "Profiles")
        daily = true
    }

    init(profile: ProfileHome, pool: UUID) throws {
        home = profile.home
        profiles = profile.folder.deletingLastPathComponent()
        let root = profiles.deletingLastPathComponent()
        let indexes = try PrivateFiles.directory(root.appending(path: "GuardIndexes"))
        index = try PrivateFiles.directory(indexes.appending(path: pool.uuidString))
        daily = false
    }

    var desktopEnvironment: [String: String] {
        ["CODEX_HOME": index.path, "CODEX_SQLITE_HOME": index.path]
    }

    func configure(_ server: Process) throws {
        server.environment?["CODEX_SQLITE_HOME"] = index.path
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let path = String(decoding: try encoder.encode(index.path), as: UTF8.self)
        server.arguments?.append(contentsOf: ["-c", "sqlite_home=" + path])
    }

    // Accept only an indexed rollout for the exact thread, in the daily home
    // (daily guard only) or a real LongRun profile. Never take a path from the
    // desktop request or from error text.
    func owner(path: String, thread: String, archived: Bool) throws -> URL {
        guard UUID(uuidString: thread) != nil, path.hasPrefix("/") else { throw CodexIssue.ownership }
        func canonical(_ url: URL) throws -> String {
            guard let raw = realpath(url.path, nil) else { throw CodexIssue.ownership }
            defer { free(raw) }
            return String(cString: raw)
        }
        let root = try canonical(profiles) + "/"
        let base: String
        if path.hasPrefix(root) {
            guard let id = path.dropFirst(root.count).split(separator: "/").first,
                  UUID(uuidString: String(id))?.uuidString == String(id) else { throw CodexIssue.ownership }
            let profile = try PrivateFiles.directory(URL(fileURLWithPath: root + id), createIfMissing: false)
            base = try PrivateFiles.directory(profile.appending(path: "Codex"), createIfMissing: false).path
        } else {
            guard daily else { throw CodexIssue.ownership }
            base = try canonical(index)
        }
        let prefix = base + (archived ? "/archived_sessions/" : "/sessions/")
        let file = URL(fileURLWithPath: path)
        let name = file.lastPathComponent
        var info = stat()
        guard base != (try canonical(home)), path.hasPrefix(prefix),
              name.hasPrefix("rollout-"), name.hasSuffix("-" + thread + ".jsonl"),
              try canonical(file) == path, lstat(path, &info) == 0,
              info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG else { throw CodexIssue.ownership }
        // Also reject a symlink at the destination of the native move.
        for folder in ["sessions", "archived_sessions"] {
            if lstat(base + "/" + folder, &info) == 0 {
                guard info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFDIR,
                      info.st_mode & 0o022 == 0 else { throw CodexIssue.ownership }
            } else if errno != ENOENT { throw CodexIssue.ownership }
        }
        return URL(fileURLWithPath: base, isDirectory: true)
    }

    /// The current app-server has already unloaded the thread and rejected the
    /// move across homes. Ask the same installed Codex to do the move in the
    /// original home with ephemeral, signed-out auth. No login is transferred.
    @MainActor func archive(_ action: ArchiveAction, endpoint: Endpoint) async throws -> JSON {
        let current = try CodexChannel(endpoint: endpoint)
        defer { current.close() }
        try await current.initialize(home: home, store: nil)
        let path = try await action.indexedPath(current)
        let origin = try owner(path: path, thread: action.thread, archived: action.restore)
        let scratch = try PrivateFiles.directory(URL.temporaryDirectory.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: scratch) }
        let process = Process()
        process.executableURL = try await Installation.checked().cli
        guard endpoint.validSocket() else { throw CodexIssue.ownership }
        process.currentDirectoryURL = scratch
        process.environment = ["CODEX_HOME": origin.path, "HOME": scratch.path, "CFFIXED_USER_HOME": scratch.path,
                               "TMPDIR": scratch.path + "/", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        process.arguments = ["app-server", "--listen", "stdio://", "-c", "cli_auth_credentials_store=\"ephemeral\""]
        try configure(process)
        process.standardError = FileHandle.nullDevice
        let server = CodexChannel(stream: Stdio(configure: process), readOnly: false)
        defer {
            server.close()
            if process.isRunning { process.terminate() }
        }
        try process.run()
        try await server.initialize(home: origin, store: "ephemeral")
        let account = try await server.request("account/read", ["refreshToken": false])
        guard account["account"] is NSNull, try await action.indexedPath(server) == path,
              try await action.indexedPath(current) == path, endpoint.validSocket()
        else { throw CodexIssue.ownership }
        return try await server.request(action.method, ["threadId": action.thread])
    }
}

struct ArchiveAction {
    let thread: String
    let restore: Bool

    var method: String { restore ? "thread/unarchive" : "thread/archive" }
    var notification: String { restore ? "thread/unarchived" : "thread/archived" }

    @MainActor func indexedPath(_ channel: CodexChannel) async throws -> String {
        let response = try await channel.request("thread/list", [
            "includedThreadIds": [thread], "currentAccountOnly": false, "modelProviders": [String](),
            "sourceKinds": ["appServer", "vscode", "cli"], "archived": restore,
            "limit": 2, "useStateDbOnly": true
        ])
        guard let rows = response["data"] as? [JSON], rows.count == 1, let row = rows.first,
              row["id"] as? String == thread, row["ephemeral"] as? Bool == false,
              (row["status"] as? JSON)?["type"] as? String == "notLoaded",
              let path = row["path"] as? String else { throw CodexIssue.ownership }
        return path
    }
}

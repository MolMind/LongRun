import Foundation
import LongRunCore

/// Only user-supplied platform API credentials are accepted. Browser sessions,
/// refresh tokens and exported sign-in state are not API credentials.
package struct PlatformKey: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    fileprivate let value: String
    package var description: String { "<API Key>" }
    package var debugDescription: String { description }

    package init(_ input: String, allowJSON: Bool) throws {
        guard input.utf8.count <= 8192 else { throw CodexIssue.invalidKey }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw: String
        if allowJSON && trimmed.hasPrefix("{") {
            guard let object = try? JSONDecoder().decode([String: String].self, from: Data(trimmed.utf8)),
                object.count == 1,
                let key = object["OPENAI_API_KEY"] ?? object["apiKey"] ?? object["token"]
            else { throw CodexIssue.invalidKey }
            raw = key.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            raw = trimmed
        }
        guard raw.hasPrefix("sk-"), (20...512).contains(raw.utf8.count),
            raw.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            })
        else { throw CodexIssue.invalidKey }
        value = raw
    }

    package var fingerprint: String { PrivateFiles.fingerprint("longrun-api-key", value) }
}

extension CodexConnection {
    func storeAPIKey(_ key: PlatformKey, name: String) async throws -> Profile {
        guard !profile.test, endpoint.desktop == nil, try await isSignedOut() else { throw CodexIssue.ownership }
        let result = try await request("account/login/start", ["type": "apiKey", "apiKey": key.value])
        guard result["type"] as? String == "apiKey", try await hasAPIKey() else { throw CodexIssue.login }
        // A login receipt confirms storage, not billing balance or model access.
        var resultProfile = Profile(id: profile.id, owner: key.fingerprint, account: key.fingerprint, name: name)
        resultProfile.source = .apiKey
        return resultProfile
    }

    func hasAPIKey() async throws -> Bool {
        let info = try await request("account/read", ["refreshToken": false])
        return (info["account"] as? JSON)?["type"] as? String == "apiKey"
    }
}

extension Accounts {
    package func addAPIKey(_ key: PlatformKey, id: UUID, name: String) async throws -> Profile {
        try await use(id, exclusive: true, apiKey: true) { try await $0.storeAPIKey(key, name: name) }
    }

    /// Use the official account and limit APIs only. No login file, token,
    /// conversation, daemon socket or GUI of the user's Codex is accessed.
    package func linkedProfile(name: String, matching previous: Profile? = nil) async throws -> Profile {
        guard previous == nil || previous?.source == .linkedCodex else { throw CodexIssue.ownership }
        guard !readingLinked else { throw StorageError.busy }
        readingLinked = true
        defer { readingLinked = false }
        return try await withLocalReader { channel in
            try await channel.linkedSnapshot(name: name, matching: previous)
        }
    }

    func withLocalReader<T: Sendable>(history: Bool = false, _ work: (CodexChannel) async throws -> T) async throws -> T {
        try await localChannel(history: history, switching: false, proxy: false, work)
    }

    func localChannel<T: Sendable>(history: Bool, switching: Bool, proxy: Bool, allowFallback: Bool = false,
                                   _ work: (CodexChannel) async throws -> T) async throws -> T {
        let installation = try await install()
        let user = FileManager.default.homeDirectoryForCurrentUser
        let home = user.appending(path: ".codex", directoryHint: .isDirectory)
        let useProxy = proxy && Desktop.mainEndpoint() != nil
        if useProxy, let endpoint = Desktop.mainEndpoint() {
            let channel = try CodexChannel(endpoint: endpoint)
            defer { channel.close() }
            let endpointHome = endpoint.codexHome.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? home
            try await channel.initialize(home: endpointHome, store: nil)
            guard Desktop.mainEndpoint() == endpoint else { throw CodexIssue.mainControl }
            return try await work(channel)
        }
        guard switching || FileManager.default.fileExists(atPath: home.path) else { throw CodexIssue.localLogin }
        let process = Process()
        process.executableURL = installation.cli
        process.arguments = useProxy ? ["app-server", "proxy"] : ["app-server", "--listen", "stdio://"]
        process.currentDirectoryURL = PrivateFiles.root
        process.environment = [
            "HOME": user.path, "CODEX_HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "LANG": "en_US.UTF-8", "TMPDIR": URL.temporaryDirectory.path,
        ]
        process.standardError = FileHandle.nullDevice
        let channel = CodexChannel(stream: Stdio(configure: process), readOnly: !switching, history: history, mainMonitor: history)
        let result: Result<T, Error>
        var initialized = false
        do {
            try Task.checkCancellation()
            try process.run()
            try await channel.initialize(home: home, store: nil)
            initialized = true
            result = try await .success(work(channel))
        } catch {
            result = .failure(error)
        }
        channel.close()
        // Let the short-lived server shut down on EOF before terminating it.
        for _ in 0..<20 where process.isRunning && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(25))
        }
        if process.isRunning { process.terminate() }
        try Task.checkCancellation()
        // Older desktop builds have no daemon. Never retry a submitted switch.
        if useProxy && switching && allowFallback && !initialized {
            return try await localChannel(history: history, switching: switching, proxy: false, work)
        }
        return try result.get()
    }
}

extension CodexChannel {
    func linkedSnapshot(name: String, matching previous: Profile?) async throws -> Profile {
        let identity: Identity
        do { identity = try await self.identity() } catch CodexIssue.login { throw CodexIssue.localLogin }
        if let previous, previous.source != .linkedCodex || previous.owner != identity.owner {
            throw CodexIssue.identity
        }
        let limits = try await readLimits(for: identity)
        var result = previous ?? Profile(owner: identity.owner, account: limits.account, name: name)
        guard result.account == limits.account else { throw CodexIssue.identity }
        result.emailDigest = identity.emailDigest
        result.updateContact(identity.email)
        result.source = .linkedCodex
        result.history.append(limits)
        result.needsLogin = false
        result.readFailed = false
        return result
    }
}

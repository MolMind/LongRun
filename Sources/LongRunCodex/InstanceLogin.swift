import CryptoKit
import Darwin
import Foundation
import LongRunCore
import Security

/// Treat Codex sign-in data as an opaque value. Only the two local Codex
/// backends can store it. No credentials go into the journal, RPC or argv.
struct LoginValue: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    fileprivate let bytes: Data
    var description: String { "<Codex login>" }
    var debugDescription: String { description }
    var digest: String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }

    init(_ bytes: Data) throws {
        guard !bytes.isEmpty, bytes.count <= 1_048_576,
              (try? JSONSerialization.jsonObject(with: bytes)) is JSON else { throw CodexIssue.credentialStore }
        self.bytes = bytes
    }

    func check(_ profile: Profile) throws {
        guard profile.source == nil, !profile.needsLogin,
              let record = try? JSONSerialization.jsonObject(with: bytes) as? JSON,
              (record["auth_mode"] as? String ?? "chatgpt").lowercased() == "chatgpt",
              let login = record["tokens"] as? JSON, let account = login["account_id"] as? String,
              !account.isEmpty, PrivateFiles.fingerprint(account) == profile.account,
              (login["access_token"] as? String)?.isEmpty == false
        else { throw CodexIssue.identity }
    }
}

enum LoginStore: Equatable {
    case file(URL), keyring(URL)

    static func resolve(_ mode: String, home: URL) throws -> Self {
        switch mode {
        case "keyring": return .keyring(home)
        case "file": return .file(home)
        case "auto":
            // Do not guess when the keychain is inaccessible.
            if try LoginStore.keyring(home).read() != nil { return .keyring(home) }
            return try LoginStore.file(home).read() == nil ? .keyring(home) : .file(home)
        default: throw CodexIssue.credentialStore
        }
    }

    private static func query(_ home: URL) -> [CFString: Any] {
        let path = home.resolvingSymlinksInPath().path
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return [kSecClass: kSecClassGenericPassword, kSecAttrService: "Codex Auth", kSecAttrAccount: "cli|" + digest]
    }

    // A user's .codex may be 0755. Only the actual auth file must be 0600.
    private static func withFolder<T>(_ home: URL, _ body: (Int32) throws -> T) throws -> T {
        let folder = open(home.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard folder >= 0 else { throw StorageError.unsafePath }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0
        else { throw StorageError.unsafePath }
        return try body(folder)
    }

    private static func readFile(_ folder: Int32) throws -> LoginValue? {
        let fd = openat(folder, "auth.json", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw StorageError.unsafePath }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size <= 1_048_576
        else { throw StorageError.unsafePath }
        return try LoginValue(handle.read(upToCount: 1_048_577) ?? Data())
    }

    func read() throws -> LoginValue? {
        switch self {
        case .file(let home): return try Self.withFolder(home, Self.readFile)
        case .keyring(let home):
            var query = Self.query(home)
            query[kSecReturnData] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
            var value: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &value)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let bytes = value as? Data else { throw CodexIssue.keychain }
            return try LoginValue(bytes)
        }
    }

    func replace(_ previous: LoginValue?, with next: LoginValue?) throws {
        guard try read() == previous else { throw CodexIssue.credentialChanged }
        guard next != previous else { return }
        switch self {
        case .file(let home):
            try Self.withFolder(home) { folder in
                let temp = ".longrun-" + UUID().uuidString
                if let next {
                    let fd = openat(folder, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
                    guard fd >= 0 else { throw StorageError.write }
                    defer { unlinkat(folder, temp, 0) }
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    defer { try? handle.close() }
                    try handle.write(contentsOf: next.bytes)
                    try handle.synchronize()
                    guard try Self.readFile(folder) == previous else { throw CodexIssue.credentialChanged }
                    let flags = previous == nil ? UInt32(RENAME_EXCL) : 0
                    guard renameatx_np(folder, temp, folder, "auth.json", flags) == 0 else { throw StorageError.write }
                } else {
                    guard try Self.readFile(folder) == previous, unlinkat(folder, "auth.json", 0) == 0
                    else { throw CodexIssue.credentialChanged }
                }
                guard fsync(folder) == 0 else { throw StorageError.write }
            }
        case .keyring(let home):
            var query = Self.query(home)
            let status: OSStatus
            if let next, previous == nil {
                query[kSecValueData] = next.bytes
                status = SecItemAdd(query as CFDictionary, nil)
            } else if let next {
                status = SecItemUpdate(query as CFDictionary, [kSecValueData: next.bytes] as CFDictionary)
            } else {
                status = SecItemDelete(query as CFDictionary)
            }
            guard status == errSecSuccess else { throw CodexIssue.keychain }
        }
        guard try read() == next else { throw CodexIssue.credentialChanged }
    }
}

/// Kept only until the new official server confirms both user and workspace.
/// Refuse to undo a user sign-in or a refresh that raced the launch.
struct LoginChange {
    let destination: LoginStore
    let original: LoginValue?
    let selected: LoginValue

    init(destination: LoginStore, selected: LoginValue) throws {
        self.destination = destination
        original = try destination.read()
        self.selected = selected
    }

    func commit() throws {
        do { try destination.replace(original, with: selected) }
        catch CodexIssue.credentialChanged {
            // The comparison failed. Even if somebody else selected the
            // same account, that write does not belong to this transaction.
            throw CodexIssue.credentialChanged
        } catch StorageError.write {
            if (try? destination.read()) == selected { try rollback() }
            throw StorageError.write
        }
    }

    /// Persist the non-secret mapping only after the identity check. If a
    /// launched app could already be using the new login it owns the store.
    @MainActor func activate<T>(
        idle: () throws -> Bool, verify: () async throws -> Void,
        save: () throws -> Void, restore: () throws -> Void,
        launch: () async throws -> T
    ) async throws -> T {
        guard try idle() else { throw CodexIssue.instanceBusy }
        try commit()
        var persisted = false
        do {
            try await verify()
            try Task.checkCancellation()
            guard try idle(), try destination.read() == selected else { throw CodexIssue.credentialChanged }
            persisted = true
            try save()
            return try await launch()
        } catch {
            guard (error as? CodexIssue) != .rollbackUncertain, (try? idle()) == true
            else { throw CodexIssue.rollbackUncertain }
            try rollback()
            if persisted {
                do { try restore() } catch { throw CodexIssue.rollbackUncertain }
            }
            throw error
        }
    }

    func rollback() throws {
        guard original != selected else { return }
        do { try destination.replace(selected, with: original) }
        catch { throw CodexIssue.rollbackUncertain }
    }
}

extension Profile {
    package func renewingLogin(from fresh: Profile) throws -> Profile {
        guard owner == fresh.owner, account == fresh.account, id != fresh.id,
              (fresh.source == nil && (source == nil || source == .linkedCodex)) ||
              (fresh.source == .apiKey && source == .apiKey) else { throw CodexIssue.identity }
        var result = self
        result.source = fresh.source
        if fresh.openLoginOnExpiry == true { result.openLoginOnExpiry = true }
        if let digest = fresh.emailDigest {
            result.emailDigest = digest
            result.updateContact(fresh.email)
        }
        if let reading = fresh.history.last { result.history.append(reading) }
        result.needsLogin = false
        result.readFailed = false
        result.guardLoginExpiredAt = nil
        return result
    }
}

extension LoginStore {
    // Move the new login locally. Logging out the pending backend would revoke it.
    func transfer(_ fresh: Profile, to destination: LoginStore, save: () throws -> Void) throws {
        guard self != destination, let login = try read() else { throw CodexIssue.credentialStore }
        if fresh.source == .apiKey {
            guard let record = try JSONSerialization.jsonObject(with: login.bytes) as? JSON,
                  let raw = record["OPENAI_API_KEY"] as? String,
                  try PlatformKey(raw, allowJSON: false).fingerprint == fresh.account else { throw CodexIssue.identity }
        } else {
            try login.check(fresh)
        }
        let change = try LoginChange(destination: destination, selected: login)
        try change.commit()
        do {
            try replace(login, with: nil)
            do { try save() }
            catch {
                do { try replace(nil, with: login) }
                catch { throw CodexIssue.rollbackUncertain }
                throw error
            }
        } catch {
            try change.rollback()
            throw error
        }
    }
}

extension Accounts {
    private func idleBinding(for previous: Profile, in bindings: [LoginBinding]) throws -> LoginBinding? {
        let binding = bindings.first { $0.id == previous.id }
        if let binding {
            guard binding.owner == previous.owner, binding.account == previous.account else { throw CodexIssue.identity }
            if let runtime = try binding.runtime() {
                guard try Desktop.idle(runtime) else { throw CodexIssue.instanceBusy }
            } else {
                guard try Desktop.mainIdle() else { throw CodexIssue.instanceBusy }
            }
        }
        return binding
    }

    package func readyForReauthorization(_ profile: Profile) throws -> Bool {
        guard !switchingInstance, !active.contains(profile.id), Desktop.running(profile.id) == nil else { return false }
        do {
            _ = try idleBinding(for: profile, in: LoginBinding.load())
            return true
        } catch CodexIssue.instanceBusy { return false }
    }

    package func renewLogin(_ previous: Profile, from fresh: Profile, save: (Profile) throws -> Void) throws {
        let updated = try previous.renewingLogin(from: fresh)
        guard !switchingInstance, !active.contains(previous.id), !active.contains(fresh.id),
              Desktop.running(previous.id) == nil else { throw StorageError.busy }
        let lock = try LoginBinding.acquire()
        defer { withExtendedLifetime(lock) {} }
        let bindings = try LoginBinding.load()
        let binding = try idleBinding(for: previous, in: bindings)
        let pending = try ProfileHome(id: fresh.id, createIfMissing: false)
        let target = try ProfileHome(id: previous.id)
        let leases = try (FileLease(pending.lock), FileLease(target.lock))
        defer { withExtendedLifetime(leases) {} }
        guard try Endpoint.current(target) == nil, try Endpoint.current(pending) == nil else { throw StorageError.busy }
        try LoginStore.keyring(pending.home).transfer(fresh, to: .keyring(target.home)) {
            try binding?.detachLocked()
            do { try save(updated) }
            catch {
                if binding != nil { try LoginBinding.save(bindings) }
                throw error
            }
        }
    }
}

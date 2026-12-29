import Darwin
import Foundation
import LongRunCore

extension ProfileHome {
    /// Copy missing packages only. Never merge files into a tool the destination already has.
    func copyMissingTools(from source: ProfileHome) throws {
        let manager = FileManager.default
        // Codex may create 0755 subdirectories under its private home. Check the
        // owner and reject writable shared directories or links at either end.
        func kind(_ url: URL) throws -> mode_t? {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw StorageError.unsafePath
            }
            guard info.st_uid == getuid(), info.st_mode & 0o022 == 0 else { throw StorageError.unsafePath }
            return info.st_mode & S_IFMT
        }
        func ensureDirectory(_ url: URL) throws {
            if let existing = try kind(url) {
                guard existing == S_IFDIR else { throw StorageError.unsafePath }
            } else {
                try PrivateFiles.directory(url)
            }
        }
        func copyContents(_ folder: URL, into destination: URL) throws {
            for item in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                try Task.checkCancellation()
                let name = item.lastPathComponent
                guard !name.hasPrefix(".env"), !["auth.json", "config.toml", ".git"].contains(name) else { continue }
                let target = destination.appending(path: name)
                switch try kind(item) {
                case S_IFDIR: try copyContents(item, into: PrivateFiles.directory(target))
                case S_IFREG: try manager.copyItem(at: item, to: target)
                default: throw StorageError.unsafePath
                }
            }
        }
        func importPackages(_ folder: URL, into destination: URL, levels: Int) throws {
            guard let type = try kind(folder) else { return }
            guard type == S_IFDIR else { throw StorageError.unsafePath }
            try ensureDirectory(destination)
            for item in try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                let name = item.lastPathComponent
                guard try kind(item) == S_IFDIR else { continue }
                let target = destination.appending(path: name)
                if levels > 0 {
                    try importPackages(item, into: target, levels: levels - 1)
                    continue
                }
                if folder.lastPathComponent == "skills", try kind(item.appending(path: "SKILL.md")) != S_IFREG { continue }
                guard try kind(target) == nil else { continue }
                let staging = try PrivateFiles.directory(temp.appending(path: UUID().uuidString))
                defer { try? manager.removeItem(at: staging) }
                try copyContents(item, into: staging)
                try manager.moveItem(at: staging, to: target)
            }
        }
        try importPackages(source.home.appending(path: "skills"), into: home.appending(path: "skills"), levels: 0)
        // Only plugin packages are portable. Keep registries and login state local.
        let plugins = source.home.appending(path: "plugins")
        guard let type = try kind(plugins) else { return }
        guard type == S_IFDIR else { throw StorageError.unsafePath }
        let destination = home.appending(path: "plugins")
        try ensureDirectory(destination)
        try importPackages(plugins.appending(path: "cache"), into: destination.appending(path: "cache"), levels: 1)
    }
}

extension ProfileHome {
    /// Once per pool, never repopulate a package the user deliberately
    /// removed. A non-portable legacy plugin must not block native startup.
    func seedTools(from source: ProfileHome) async throws {
        let marker = instanceLock.deletingLastPathComponent().appending(path: "tools-seeded.json")
        guard try PrivateFiles.read(Bool.self, from: marker) != true else { return }
        let lease = try FileLease(instanceLock)
        defer { withExtendedLifetime(lease) {} }
        do {
            try await Task.detached(priority: .utility) { try copyMissingTools(from: source) }.value
            try PrivateFiles.store(true, at: marker)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Keep the original folders untouched. Existing packages remain
            // authoritative and the next launch can retry missing ones.
        }
        try Task.checkCancellation()
    }
}

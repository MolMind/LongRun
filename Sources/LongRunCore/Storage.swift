import CryptoKit
import Darwin
import Foundation

package enum StorageError: Error {
    case unsafePath, busy, write, invalid
}

package enum PrivateFiles {
    package static var root: URL {
        URL.applicationSupportDirectory.appending(path: "LongRun", directoryHint: .isDirectory)
    }

    @discardableResult
    package static func directory(_ url: URL, createIfMissing: Bool = true) throws -> URL {
        if createIfMissing && mkdir(url.path, 0o700) < 0 && errno != EEXIST { throw StorageError.unsafePath }
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
            info.st_uid == getuid(), (info.st_mode & 0o077) == 0
        else { throw StorageError.unsafePath }
        return url
    }

    package static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw StorageError.unsafePath }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
            info.st_uid == getuid(), (info.st_mode & 0o077) == 0,
            info.st_size <= 16 * 1024 * 1024
        else { throw StorageError.unsafePath }
        return try JSONDecoder().decode(type, from: file.readToEnd() ?? Data())
    }

    package static func store<T: Encodable>(_ value: T, at url: URL) throws {
        try write(JSONEncoder().encode(value), to: url)
    }

    /// Durably replace a single-owner file before any external action.
    package static func write(_ bytes: Data, to url: URL) throws {
        let folder = try directory(url.deletingLastPathComponent())
        let next = folder.appending(path: "." + UUID().uuidString)
        let fd = open(next.path, O_CREAT | O_WRONLY | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw StorageError.write }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close(); unlink(next.path) }
        try file.write(contentsOf: bytes)
        try file.synchronize()
        guard rename(next.path, url.path) == 0 else { throw StorageError.write }
        let parent = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard parent >= 0 else { throw StorageError.write }
        defer { close(parent) }
        guard fsync(parent) == 0 else { throw StorageError.write }
    }

    package static func fingerprint(_ values: String...) -> String {
        let data = values.map { "\($0.utf8.count):\($0)" }.joined().utf8
        return SHA256.hash(data: Data(data)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Held across the full lifetime of the process using a credential store.
package final class FileLease: Sendable {
    private let fd: Int32
    package init(_ file: URL) throws {
        let fd = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw StorageError.unsafePath }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
            info.st_uid == getuid(), info.st_mode & 0o077 == 0
        else {
            close(fd)
            throw StorageError.unsafePath
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw StorageError.busy
        }
        self.fd = fd
    }
    deinit { close(fd) }
}

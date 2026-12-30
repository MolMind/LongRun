import Darwin
import Foundation
import LongRunCore
import SQLite3

/// Read only counters for threads already matched by the authenticated window.
/// The index follows the desktop environment, even after an account rotation.
enum IndexedUsage {
    static func read(_ targets: [Target], in home: URL) -> [String: Int] {
        guard !targets.isEmpty, owned(home.path, type: S_IFDIR),
              let names = try? FileManager.default.contentsOfDirectory(atPath: home.path),
              let version = names.compactMap({ name -> Int? in
                  guard let match = name.wholeMatch(of: /state_([1-9][0-9]*)\.sqlite/) else { return nil }
                  return Int(match.1)
              }).max() else { return [:] }
        let file = home.appending(path: "state_\(version).sqlite")
        guard owned(file.path, type: S_IFREG),
              ["-wal", "-shm", "-journal"].allSatisfy({ owned(file.path + $0, type: S_IFREG, optional: true) })
        else { return [:] }
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_PRIVATECACHE | SQLITE_OPEN_NOFOLLOW
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(file.path, &db, flags, nil) == SQLITE_OK,
              sqlite3_db_readonly(db, "main") == 1,
              sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;", nil, nil, nil) == SQLITE_OK
        else { return [:] }
        // A busy, absent or incompatible index must never hold up a guard.
        let sql = """
            SELECT cwd, tokens_used FROM threads
            WHERE id = ? AND archived = 0 AND source IN ('vscode', 'appServer', 'cli')
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(statement) }

        var result = [String: Int]()
        for target in targets where target.identified && UUID(uuidString: target.thread) != nil {
            if Task.isCancelled { break }
            target.thread.withCString { id in
                defer {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                }
                guard sqlite3_bind_text(statement, 1, id, -1, nil) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_type(statement, 0) == SQLITE_TEXT,
                      sqlite3_column_type(statement, 1) == SQLITE_INTEGER,
                      let raw = sqlite3_column_text(statement, 0),
                      let cwd = String(validatingCString: UnsafeRawPointer(raw).assumingMemoryBound(to: CChar.self)),
                      !cwd.isEmpty, cwd.utf8.count == sqlite3_column_bytes(statement, 0),
                      PrivateFiles.fingerprint(cwd) == target.workspace else { return }
                let total = sqlite3_column_int64(statement, 1)
                guard (0...1_000_000_000_000).contains(total), sqlite3_step(statement) == SQLITE_DONE else { return }
                result[target.id] = Int(total)
            }
        }
        return result
    }

    private static func owned(_ path: String, type: mode_t, optional: Bool = false) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return optional && errno == ENOENT }
        return info.st_uid == getuid() && info.st_mode & 0o022 == 0 && info.st_mode & S_IFMT == type
    }
}

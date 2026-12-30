import Foundation
import Darwin
import SQLite3
import Testing
import LongRunCore
@testable import LongRunCodex

struct IndexedUsageTests {
    private let directory = "/fixture/含空格 workspace"
    private func target(_ id: UUID = UUID(), path: String? = nil) -> Target {
        Target(environment: .daily, host: "local", account: "profile", workspace: PrivateFiles.fingerprint(path ?? directory),
               thread: id.uuidString.lowercased())
    }

    private func withIndex(_ body: (URL, OpaquePointer) throws -> Void) throws {
        // SQLITE_OPEN_NOFOLLOW also checks the macOS /var -> /private/var prefix.
        let absolute = try #require(realpath(URL.temporaryDirectory.path, nil))
        defer { free(absolute) }
        let temporary = URL(fileURLWithPath: String(cString: absolute), isDirectory: true)
        let root = try PrivateFiles.directory(temporary.appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        var raw: OpaquePointer?
        let url = root.appending(path: "state_5.sqlite")
        try #require(sqlite3_open(url.path, &raw) == SQLITE_OK)
        let db = try #require(raw)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, """
            CREATE TABLE threads (id TEXT PRIMARY KEY, cwd TEXT, source TEXT, archived INTEGER, tokens_used);
            """, nil, nil, nil) == SQLITE_OK)
        try body(root, db)
    }

    @Test func isolatedReadMatchesOnlyExactLiveThreadAndDirectory() throws {
        try withIndex { root, db in
            let id = UUID()
            let first = target(id), other = target(), wrong = target(id, path: "/other"), archived = target()
            let missing = target(), child = target(), invalid = target(), giant = target(), fraction = target()
            try #require(sqlite3_exec(db, """
                PRAGMA journal_mode=WAL;
                INSERT INTO threads VALUES
                  ('\(first.thread)', '\(directory)', 'vscode', 0, 300000000),
                  ('\(other.thread)', '\(directory)', 'appServer', 0, 42),
                  ('\(archived.thread)', '\(directory)', 'vscode', 1, 999),
                  ('\(child.thread)', '\(directory)', 'subAgent', 0, 100),
                  ('\(invalid.thread)', '\(directory)', 'vscode', 0, -1),
                  ('\(giant.thread)', '\(directory)', 'vscode', 0, 1000000000001),
                  ('\(fraction.thread)', '\(directory)', 'vscode', 0, 3.2);
                """, nil, nil, nil) == SQLITE_OK)
            let targets = [first, other, wrong, archived, missing, child, invalid, giant, fraction]
            #expect(IndexedUsage.read(targets, in: root) == [first.id: 300000000, other.id: 42])
            try #require(sqlite3_exec(db, "UPDATE threads SET tokens_used = 300000150 WHERE id = '\(first.thread)'", nil, nil, nil) == SQLITE_OK)
            #expect(IndexedUsage.read([first], in: root) == [first.id: 300000150])
            #expect(IndexedUsage.read([missing], in: root).isEmpty)
        }
    }

    @Test func missingBusyOrUntrustedIndexFailsQuietly() throws {
        try withIndex { root, db in
            let record = target()
            try #require(sqlite3_exec(db, """
                INSERT INTO threads VALUES ('\(record.thread)', '\(directory)', 'vscode', 0, 19);
                BEGIN EXCLUSIVE;
                """, nil, nil, nil) == SQLITE_OK)
            #expect(IndexedUsage.read([record], in: root).isEmpty)
            try #require(sqlite3_exec(db, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
            let file = root.appending(path: "state_5.sqlite")
            #expect(IndexedUsage.read([record], in: root)[record.id] == 19)
            let missing = try PrivateFiles.directory(root.appending(path: "missing"))
            #expect(IndexedUsage.read([record], in: missing).isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: missing.path).isEmpty)
            try FileManager.default.createSymbolicLink(at: missing.appending(path: file.lastPathComponent), withDestinationURL: file)
            #expect(IndexedUsage.read([record], in: missing).isEmpty)
            try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: file.path)
            #expect(IndexedUsage.read([record], in: root).isEmpty)
        }
    }
}

@MainActor private final class UsageChannel: CodexChannel {
    var calls = [String]()
    override func request(_ method: String, _ params: JSON = [:], timeout: Int = 18) async throws -> JSON {
        guard method == "account/usage/read", let id = params["threadId"] as? String, params.count == 1 else {
            throw CodexIssue.ownership
        }
        calls.append(id)
        return ["threadUsage": ["threadId": id, "groups": [["totalTokens": 501]]] as JSON]
    }
}

extension IndexedUsageTests {
    @Test @MainActor func batchReadsMatchSeveralThreadsAndKeepNetworkFallbackBounded() async throws {
        let first = target(), second = target(), missed = target(), other = target()
        let temporary = try #require(realpath(URL.temporaryDirectory.path, nil))
        defer { free(temporary) }
        let root = try PrivateFiles.directory(URL(fileURLWithPath: String(cString: temporary)).appending(path: UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: root) }
        var raw: OpaquePointer?
        try #require(sqlite3_open(root.appending(path: "state_12.sqlite").path, &raw) == SQLITE_OK)
        let db = try #require(raw)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, """
            CREATE TABLE threads (id TEXT PRIMARY KEY, cwd TEXT, source TEXT, archived INTEGER, tokens_used INTEGER);
            INSERT INTO threads VALUES
                ('\(first.thread)','\(directory)','vscode',0,1100),
                ('\(second.thread)','\(directory)','vscode',0,2200);
            """, nil, nil, nil) == SQLITE_OK)
        // A stale lower version must not win the selection.
        try Data().write(to: root.appending(path: "state_5.sqlite"))
        let channel = UsageChannel(stream: Stdio(configure: Process()), readOnly: false)
        defer { channel.close() }
        let now = Date()
        let observations = [first, second, missed, other].map { Observation(target: $0, turn: "one", activity: .running, time: now) }
        let skipped = await channel.usageSamples(in: observations, cursors: nil, home: root)
        #expect(skipped.isEmpty && channel.calls.isEmpty)
        let result = await channel.usageSamples(in: observations, cursors: [:], home: root)
        #expect(result[first.id]?.total == 1100 && result[second.id]?.total == 2200)
        #expect(result[first.id]?.source == .index && result[second.id]?.source == .index)
        #expect(result.count == 3 && channel.calls == [missed.thread])
        #expect(result[missed.id]?.source == .estimate && result[missed.id]?.total == 501)

        var state = WatchState()
        state.grant(first, at: now)
        state.records[first.id]?.observe(observations[0])
        state.measure(observations[0], previous: .observing, created: now, queried: true, total: 1100, source: .index)
        let secondPass = await channel.usageSamples(in: [observations[0]], cursors: state.usageCursors, home: root)
        #expect(secondPass.isEmpty && channel.calls == [missed.thread])
    }
}

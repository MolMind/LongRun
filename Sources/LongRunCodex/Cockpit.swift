import Foundation
import SQLite3
import LongRunCore

/// Only the index and historical percentages. No login files or credential columns.
package enum Cockpit {
    package static func load(from directory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".cockpit_tools")) throws -> [Profile] {
        func query(_ file: String, _ sql: String, row: (OpaquePointer) -> Void) throws {
            let url = directory.appending(path: file)
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK
            else { throw CodexIssue.incompatible }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement
            else { throw CodexIssue.incompatible }
            defer { sqlite3_finalize(statement) }
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW: row(statement)
                case SQLITE_DONE: return
                default: throw CodexIssue.incompatible
                }
            }
        }
        var entries = [Profile]()
        var indices = [String: Int]()
        try query("codex_accounts.sqlite", """
            SELECT account_id, email, name, plan_type, subscription_active_until FROM summaries WHERE source=0 ORDER BY position LIMIT 5000
            """) { row in
            guard let raw = sqlite3_column_text(row, 0), let text = sqlite3_column_text(row, 1) else { return }
            let id = String(cString: raw)
            let email = String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, indices[id] == nil, email.contains("@"), email.count <= 254,
                  email.rangeOfCharacter(from: .controlCharacters) == nil else { return }
            let key = PrivateFiles.fingerprint("cockpit", id)
            var profile = Profile(owner: key, account: key, name: String(email.prefix(32)))
            profile.emailDigest = PrivateFiles.fingerprint(email.lowercased())
            profile.updateContact(email, nickname: sqlite3_column_text(row, 2).map { String(cString: $0) })
            let plan = Subscription.title(sqlite3_column_text(row, 3).map { String(cString: $0) })
            let until = sqlite3_column_text(row, 4).flatMap { text -> Date? in
                let value = String(cString: text)
                return (try? Date(value, strategy: .iso8601)) ??
                    (try? Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            }
            profile.cockpitSubscription = Subscription(plan: plan, until: until)
            profile.source = .cockpit
            profile.needsLogin = true
            indices[id] = entries.count
            entries.append(profile)
        }
        try? query("codex-quota-history-v1.sqlite", """
            SELECT account_id, observed_at, short_remaining, weekly_remaining
            FROM quota_samples WHERE (account_id, observed_at) IN
              (SELECT account_id, max(observed_at) FROM quota_samples GROUP BY account_id)
            """) { row in
            guard let raw = sqlite3_column_text(row, 0), let i = indices[String(cString: raw)] else { return }
            let date = Date(timeIntervalSince1970: sqlite3_column_double(row, 1) / 1000)
            guard date <= Date(), date.timeIntervalSince1970 > 0 else { return }
            func value(_ column: Int32) -> Int? {
                let n = sqlite3_column_int64(row, column)
                return sqlite3_column_type(row, column) == SQLITE_INTEGER && (0...100).contains(n) ? Int(n) : nil
            }
            entries[i].cockpitSnapshot = .init(at: date, short: value(2), weekly: value(3))
        }
        return entries
    }
}

extension Book {
    package mutating func withdrawCockpit(_ ids: Set<UUID>) {
        let batch = accounts.filter {
            ids.contains($0.id) && $0.source == .cockpit && $0.needsLogin && $0.history.last == nil
        }
        let withdrawn = Set(batch.map(\.id))
        withdrawnCockpit.append(contentsOf: batch)
        accounts.removeAll { withdrawn.contains($0.id) }
    }

    package func cockpitIndex(_ row: Profile) -> Int? {
        accounts.firstIndex {
            $0.source == .cockpit ? $0.account == row.account :
                $0.source != .apiKey && row.emailDigest != nil && $0.emailDigest == row.emailDigest
        }
    }

    @discardableResult
    package mutating func importCockpit(_ rows: [Profile]) -> Int {
        let before = accounts.count
        for row in rows where row.source == .cockpit && row.emailDigest != nil {
            if let i = cockpitIndex(row) {
                guard accounts[i].emailDigest == row.emailDigest else { continue }
                if accounts[i].source == .cockpit { accounts[i].cockpitSnapshot = row.cockpitSnapshot }
                accounts[i].cockpitSubscription = row.cockpitSubscription
                accounts[i].updateContact(row.email)
            } else if let i = withdrawnCockpit.firstIndex(where: {
                $0.account == row.account && $0.emailDigest == row.emailDigest && $0.source == .cockpit
            }) {
                var old = withdrawnCockpit.remove(at: i)
                old.cockpitSubscription = row.cockpitSubscription
                old.cockpitSnapshot = row.cockpitSnapshot
                old.updateContact(row.email)
                if pool(old.poolID) == nil { old.poolID = nil }
                accounts.append(old)
            } else {
                accounts.append(row)
            }
        }
        return accounts.count - before
    }
}

import Foundation
import LongRunCore
import LongRunCodex
import SQLite3
import Testing

struct CockpitTests {
    @Test func onlyActiveIndexRowsAndLatestSnapshot() throws {
        let path = try #require(realpath(NSTemporaryDirectory(), nil))
        defer { free(path) }
        let root = URL(fileURLWithPath: String(cString: path)).appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func fixture(_ name: String, _ sql: String) throws {
            var db: OpaquePointer?
            defer { sqlite3_close(db) }
            try #require(sqlite3_open(root.appending(path: name).path, &db) == SQLITE_OK)
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        try fixture("codex_accounts.sqlite", """
            CREATE TABLE summaries(account_id TEXT, email TEXT, source INT, position INT, name TEXT, plan_type TEXT, subscription_active_until TEXT);
            INSERT INTO summaries(account_id,email,source,position) VALUES ('a','test@example.org',0,1),('b','other@example.org',1,2),
                ('a','test@example.org',0,3),('invalid','',0,4);
            UPDATE summaries SET plan_type='chatgptplusplan', subscription_active_until='2027-01-01T02:02:55Z';
            """)
        let rows = try Cockpit.load(from: root)
        #expect(rows.count == 1)
        #expect(rows.first?.cockpitSnapshot == nil)
        try fixture("codex-quota-history-v1.sqlite", """
            CREATE TABLE quota_samples(account_id TEXT, observed_at INT, short_remaining INT, weekly_remaining INT);
            INSERT INTO quota_samples VALUES ('a',2000,0,81),('a',1000,100,100),('b',3000,30,30);
            """)
        let result = try Cockpit.load(from: root)
        let p = try #require(result.first)
        #expect(p.email == "test@example.org" && p.name == "test@example.org")
        #expect(p.subscription.plan == "Plus")
        let until = try #require(p.subscription.until)
        #expect(p.subscription.remaining(at: until - 86400) == "剩余 1 天")
        #expect(p.subscription.remaining(at: until - 7200) == "剩余 2 小时")
        #expect(p.subscription.remaining(at: until - 600) == "剩余 10 分钟")
        #expect(p.subscription.remaining(at: until) == "已到期")
        #expect(Subscription.title("chatgptproplan") == "Pro")
        #expect(Subscription.title("unknown") == nil)
        #expect(Subscription(plan: "Pro", until: nil).remaining(at: until) == nil)
        var renamed = p
        renamed.name = "工作"
        renamed.updateContact(p.email, nickname: "另一名称")
        #expect(renamed.name == "工作")
        #expect(p.source == .cockpit && p.needsLogin)
        #expect(p.account == rows.first?.account)
        #expect(p.cockpitSnapshot?.short == 0 && p.cockpitSnapshot?.weekly == 81)
        #expect(p.current(at: Date()) == nil)
        #expect(TaskScope.single(p.id).candidates(result).isEmpty)
        #expect(try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(p)) == p)
    }
}

extension CockpitTests {
    @Test func explicitSelectionPreservesAssignmentsAndOnlyUpdatesChosenRows() throws {
        var book = Book()
        let pool = try book.create(name: "Test")
        func pending(_ key: String) -> Profile {
            var p = Profile(owner: key, account: key, name: key, poolID: pool.id)
            p.emailDigest = key
            p.needsLogin = true
            p.source = .cockpit
            return p
        }
        let first = pending("A"), second = pending("B")
        var linked = pending("C")
        linked.source = .linkedCodex
        book.accounts = [first, second, linked]
        book.withdrawCockpit([first.id, second.id, linked.id])
        #expect(book.accounts == [linked])
        book = try JSONDecoder().decode(Book.self, from: JSONEncoder().encode(book))
        #expect(book.importCockpit([]) == 0)
        #expect(book.importCockpit([pending("A")]) == 1)
        #expect(book.accounts == [linked, first])
        #expect(book.importCockpit([pending("A")]) == 0)
        #expect(book.withdrawnCockpit == [second])
        try book.delete(pool.id)
        #expect(book.importCockpit([pending("B")]) == 1)
        #expect(book.accounts.last?.poolID == nil)
        #expect(book.withdrawnCockpit.isEmpty)
    }
}

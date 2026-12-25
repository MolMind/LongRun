import Foundation
import Testing
@testable import LongRunCore

struct PoolTests {
    @Test func emptyBookCreateEditRemoveAndRestore() throws {
        var book = Book()
        #expect(book.pools.isEmpty)
        let first = try book.create(name: "  Work  ")
        let second = try book.create(name: "周末")
        let api = try book.create(name: "工具")
        #expect(first.name == "Work")
        #expect(first.environmentID == first.id && first.mode == .codex)
        #expect(throws: PoolIssue.duplicateName) { try book.create(name: "work") }
        #expect(throws: PoolIssue.duplicateName) { try book.rename(second.id, to: "Ｗｏｒｋ") }
        for name in ["\n ", "a\nb", String(repeating: "名", count: 33)] {
            #expect(throws: PoolIssue.invalidName) { try book.create(name: name) }
        }
        try book.rename(first.id, to: "夜间任务")
        let a = Profile(owner: "u", account: "w", name: "A")
        book.accounts.append(a)
        try book.move(a.id, to: api.id)
        #expect(book.members(api.id).map(\.id) == [a.id])
        #expect(throws: PoolIssue.unknown) { try book.move(UUID(), to: first.id) }
        #expect(throws: PoolIssue.unknown) { try book.move(a.id, to: UUID()) }
        try book.move(a.id, to: first.id)
        try book.setMode(.api, for: first.id)
        #expect(book.pool(first.id)?.mode == .api)
        let same = try book.move(a.id, to: first.id)
        #expect(same == nil && book.members(first.id).count == 1)
        let data = try JSONEncoder().encode(book)
        let restored = try JSONDecoder().decode(Book.self, from: data)
        #expect(restored == book)
        try book.delete(first.id)
        #expect(book.accounts == [a] && book.pool(first.id) == nil)
        #expect(book.members(nil).count == 1)
    }

    @Test func editUndoPreservesNewSamplesAndNeverUndoesSomeoneElse() throws {
        var book = Book()
        let first = try book.create(name: "A")
        let other = try book.create(name: "B")
        let a = Profile(owner: "a", account: "a", name: "a", poolID: first.id)
        let b = Profile(owner: "b", account: "b", name: "b", poolID: other.id)
        book.accounts = [a, b]
        let edit = try #require(try book.move(a.id, to: other.id))
        book.accounts[0].name = "最新"
        book.accounts[0].history.append(.init(account: "a", checked: Date(), windows: [], allowed: nil))
        try book.undo(edit)
        #expect(book.accounts[0].name == "最新" && book.accounts[0].history.samples.count == 1)
        #expect(book.accounts[0].poolID == first.id && book.accounts[1] == b)
        #expect(throws: PoolIssue.outdated) { try book.undo(edit) }
        let removed = try #require(try book.move(a.id, to: nil))
        try book.delete(first.id)
        #expect(!book.canUndo(removed))
        #expect(throws: PoolIssue.outdated) { try book.undo(removed) }
    }

    @Test func legacyBookImportsBothNamesWithoutCopyingOrSharingCredentials() throws {
        let a = Profile(owner: "one", account: "one", name: "A")
        let b = Profile(owner: "two", account: "two", name: "B")
        var items = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode([a, b])) as? [[String: Any]])
        items[0]["inCollection"] = true
        items[1]["inCollection"] = false
        let old: [String: Any] = [
            "accounts": items, "group": "工作", "api": "工作",
            "secondWarningAccepted": true, "pending": UUID().uuidString,
        ]
        let migrated = try JSONDecoder().decode(Book.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(migrated.pools.map(\.name) == ["工作", "工作 · API"])
        #expect(migrated.members(migrated.pools[0].id).map(\.id) == [a.id])
        #expect(migrated.members(nil) == [b])
        #expect(migrated.pending != nil && migrated.secondWarningAccepted)
        let encoded = try JSONEncoder().encode(migrated)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("inCollection"))
        #expect(try JSONDecoder().decode(Book.self, from: encoded) == migrated)
    }

    @Test func scopeRespectsPoolEvenIfOtherPoolHasMoreQuota() throws {
        var book = Book()
        let a = try book.create(name: "A")
        let b = try book.create(name: "B")
        let now = Date()
        for (pool, identity, amount) in [(a, "a", 0.0), (b, "b", 99.0)] {
            var profile = Profile(owner: identity, account: identity, name: "同名", poolID: pool.id)
            profile.history.append(
                .init(
                    account: identity, checked: now,
                    windows: [
                        .init(id: "w", minutes: 300, remaining: amount, reset: now + 4600)
                    ], allowed: amount > 0))
            book.accounts.append(profile)
        }
        let compatible = Set(book.accounts.map(\.id))
        #expect(TaskScope.pool(a.id).availability(in: book.accounts, at: now) == .exhausted)
        #expect(TaskScope.pool(b.id).availability(in: book.accounts, at: now) == .available)
        #expect(TaskScope.pool(a.id).selection(from: book.accounts, compatible: compatible, at: now) == nil)
        #expect(TaskScope.pool(b.id).selection(from: book.accounts, compatible: compatible, at: now)?.account == "b")
        #expect(
            TaskScope.single(book.accounts[0].id).selection(from: book.accounts, compatible: compatible, at: now) == nil
        )
    }

    @Test func orderedPoolsPreserveMembershipAndLegacyAPIPools() throws {
        var book = Book()
        let a = try book.create(name: "A")
        let b = try book.create(name: "B")
        let c = try book.create(name: "C")
        let profile = Profile(owner: "a", account: "a", name: "A", poolID: a.id)
        book.accounts = [profile]
        try book.movePool(a.id, to: c.id)
        #expect(book.pools == [b, c, a])
        #expect(book.members(a.id) == [profile])
        #expect(throws: PoolIssue.unknown) { try book.movePool(b.id, to: UUID()) }
        let bytes = try JSONEncoder().encode(book)
        #expect(try JSONDecoder().decode(Book.self, from: bytes) == book)
        var v2 = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var pools = try #require(v2["pools"] as? [[String: Any]])
        pools[0]["kind"] = "api"
        v2["pools"] = pools
        var upgraded = try JSONDecoder().decode(Book.self, from: JSONSerialization.data(withJSONObject: v2))
        try upgraded.move(profile.id, to: b.id)
        #expect(upgraded.members(b.id).count == 1)
        #expect(try JSONDecoder().decode(Book.self, from: JSONEncoder().encode(upgraded)) == upgraded)
        upgraded.accounts[0].poolID = UUID()
        #expect(throws: StorageError.invalid) { try JSONEncoder().encode(upgraded) }
    }

    @Test func launchPriorityAndDisplayUseSameOrder() throws {
        let id = UUID(), now = Date()
        let accounts = [(12.0, 100), (40.0, 800), (20.0, 50), (36.0, 700), (0.0, 60), (81.0, 700)].enumerated().map {
            index, pair in
            let key = String(index)
            var p = Profile(owner: key, account: key, name: key, poolID: id)
            p.history.append(
                .init(
                    account: key, checked: now,
                    windows: [.init(id: key, minutes: 300, remaining: pair.0, reset: now + Double(pair.1))],
                    allowed: pair.0 > 0))
            return p
        }
        let ids = Set(accounts.map(\.id)), scope = TaskScope.pool(id)
        let order = scope.ranked(from: accounts, compatible: ids, at: now)
        #expect(order.map(\.name) == ["3", "5", "1", "2", "0"])
        #expect(scope.selection(from: accounts, compatible: ids, at: now) == order.first)
    }
}

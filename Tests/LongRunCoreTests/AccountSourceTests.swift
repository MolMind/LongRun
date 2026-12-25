import Foundation
import Testing
@testable import LongRunCore

struct AccountSourceTests {
    @Test func sourcesSurviveRestartWithoutConfusingKeyAndSubscriptionQuota() throws {
        var book = Book()
        let pool = try book.create(name: "项目")
        var linked = Profile(owner: "one", account: "one", name: "本机", poolID: pool.id)
        linked.source = .linkedCodex
        let time = Date()
        linked.history.append(
            Reading(
                account: linked.account, checked: time,
                windows: [
                    .init(id: "week", minutes: 10080, remaining: 51, reset: time + 600)
                ], allowed: true))
        var key = Profile(owner: "two", account: "two", name: "API Key", poolID: pool.id)
        key.source = .apiKey
        book.accounts = [key, linked]
        book.pending = UUID()
        book.pendingKey = true
        let restored = try JSONDecoder().decode(Book.self, from: JSONEncoder().encode(book))
        #expect(restored == book)
        let scope = TaskScope.pool(pool.id)
        #expect(scope.candidates(restored.accounts) == [linked])
        #expect(scope.remainingPercent(in: restored.accounts, at: time) == 51)
        #expect(scope.remainingPercent(in: [key], at: time) == nil)
        #expect(scope.selection(from: [key], compatible: [key.id], at: time) == nil)
        #expect(scope.availability(in: [key], at: time) == .unknown)
        #expect(key.current(at: time) == nil)
        book.pending = nil
        #expect(throws: StorageError.invalid) { try JSONEncoder().encode(book) }
    }

    @Test func ordinaryProfilesRetainTheirOldStorageFormat() throws {
        let profile = Profile(owner: "one", account: "one", name: "专用")
        let bytes = try JSONEncoder().encode(profile)
        let saved = String(decoding: bytes, as: UTF8.self)
        #expect(!saved.contains("\"source\""))
        #expect(try JSONDecoder().decode(Profile.self, from: bytes).source == nil)
    }
}

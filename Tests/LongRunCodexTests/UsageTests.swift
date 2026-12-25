import Foundation
import Testing
import LongRunCore
@testable import LongRunCodex

@Test func onlyUseCompleteThreadEstimates() {
    func read(_ values: [Any], id: String = "a") -> Int? {
        ThreadDecoder.tokenTotal(
            ["threadUsage": ["threadId": id, "groups": values.map { ["totalTokens": $0] }] as JSON], for: "a")
    }
    #expect(read([12, 28]) == 40)
    #expect(read([12, NSNull()]) == nil)
    #expect(read([false]) == nil)
    #expect(read([10], id: "b") == nil)
    #expect(read([]) == nil)
    #expect(read([-1]) == nil)
    #expect(ThreadDecoder.tokenTotal(["summary": ["lifetimeTokens": 1000]], for: "a") == nil)
}

@Test func savedDesktopUsageChecksIdentityAndCountsOnlyIncreases() throws {
    let now = try #require(ISO8601DateFormatter().date(from: "2026-12-24T02:00:00Z"))
    let id = UUID()
    let owner = PrivateFiles.fingerprint("owner")
    let account = PrivateFiles.fingerprint("workspace")
    let profile = Profile(owner: owner, account: account, name: "fixture")
    let other = Profile(owner: owner, account: "other", name: "fixture")
    let source = """
        {"type":"session_meta","payload":{"id":"\(id.uuidString)","cwd":"/fixture","source":"vscode","originator":"longrun","creator_user_id":"owner","creator_account_id":"workspace"}}
        {"type":"event_msg","timestamp":"2026-12-23T01:00:01.000Z","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":100}}}}
        {"type":"event_msg","timestamp":"2026-12-24T01:00:01.000Z","payload":{"type":"task_started","turn_id":"first"}}
        {"type":"event_msg","timestamp":"2026-12-24T01:00:02.000Z","payload":{"type":"task_started","turn_id":"first"}}
        {"type":"event_msg","timestamp":"2026-12-24T01:00:03.000Z","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":140}}}}
        {"type":"event_msg","timestamp":"2026-12-24T01:00:04.000Z","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":120}}}}
        """
    let day = ReviewDay.index(now)
    let sample = try #require(SavedUsage.parse(Data(source.utf8), for: profile, at: now, from: day))
    #expect(sample.days.count == 1)
    #expect(sample.days[day]?.requests == 1)
    #expect(sample.days[day]?.tokens == 40)
    #expect(sample.tokens == 140)
    #expect(sample.turn == "first")
    #expect(SavedUsage.parse(Data(source.utf8), for: other, at: now, from: day) == nil)
}

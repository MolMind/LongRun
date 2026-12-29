import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

struct MainAccountTests {}

@MainActor private final class MainLoginFixture: CodexChannel {
    var calls: [String] = []
    override func request(_ method: String, _ params: JSON = [:], timeout: Int = 18) async throws -> JSON {
        calls.append(method)
        switch method {
        case "account/read":
            return ["account": ["type": "chatgpt"], "userId": "user",
                    "workspaceRouting": ["chatgptAccountId": "team"]]
        case "model/list": return ["data": [["model": "available", "isDefault": true]]]
        default: throw CodexIssue.rejected
        }
    }
}

extension MainAccountTests {
    @MainActor @Test func reusesEligibleMainLoginAndNeverPromptsOnRotation() async throws {
        let fixture = MainLoginFixture(stream: Stdio(configure: Process()), readOnly: false)
        defer { fixture.close() }
        let active = Profile(owner: PrivateFiles.fingerprint("user"), account: PrivateFiles.fingerprint("team"), name: "A")
        let other = Profile(owner: "other", account: "other", name: "B")
        let chosen = try await fixture.currentMainMember([other, active])
        #expect(chosen?.id == active.id)
        #expect(try await fixture.currentMainMember([other]) == nil)
        #expect(fixture.calls == ["account/read", "account/read"])
    }

    @MainActor @Test func validatesDestinationModelBeforeSwitching() async throws {
        let fixture = MainLoginFixture(stream: Stdio(configure: Process()), readOnly: true)
        defer { fixture.close() }
        try await fixture.checkModel(nil)
        try await fixture.checkModel("available")
        await #expect(throws: CodexIssue.model) { try await fixture.checkModel("unavailable") }
        #expect(fixture.calls == Array(repeating: "model/list", count: 3))
    }

    @MainActor @Test func matchesExactOwnerAndWorkspaceForReadOnlyMonitoring() async throws {
        let fixture = MainLoginFixture(stream: Stdio(configure: Process()), readOnly: true)
        defer { fixture.close() }
        let owner = PrivateFiles.fingerprint("user"), team = PrivateFiles.fingerprint("team")
        let wrongUser = Profile(owner: "other", account: team, name: "A")
        let wrongTeam = Profile(owner: owner, account: "other", name: "B")
        var member = Profile(owner: owner, account: team, name: "C")
        member.source = .linkedCodex
        #expect(try await fixture.currentMainMember([wrongUser, wrongTeam]) == nil)
        #expect(try await fixture.currentMainMember([wrongUser, member])?.id == member.id)
        member.source = .cockpit
        #expect(try await fixture.currentMainMember([member]) == nil)
        member.source = .apiKey
        #expect(try await fixture.currentMainMember([member]) == nil)
        #expect(fixture.calls.allSatisfy { $0 == "account/read" })
    }
}

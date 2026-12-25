import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

struct MainAccountTests {
    @Test func matchesOwnerAndWorkspaceAcrossSavedLogins() {
        let profile = Profile(owner: PrivateFiles.fingerprint("user"), account: PrivateFiles.fingerprint("team"), name: "A")
        func login(_ user: String, _ workspace: String, active: Bool = false, blocked: Bool = false) -> JSON {
            ["sessionId": user + workspace, "userId": user, "isActive": active,
             "workspaces": [["accountId": workspace, "isDeactivated": blocked] as JSON]]
        }
        var response: JSON = ["sessions": [login("other", "team", active: true), login("user", "other"),
                                           login("user", "team", blocked: true)]]
        #expect(MainLogin.match(response, profile: profile) == nil)
        response["supportsChatgptAccountSwitching"] = true
        #expect(MainLogin.match(response, profile: profile) == nil)
        response["sessions"] = [login("other", "team"), login("user", "team")]
        #expect(MainLogin.match(response, profile: profile) == MainLogin(session: "userteam", workspace: "team"))
        response["supportsChatgptAccountSwitching"] = false
        #expect(MainLogin.match(response, profile: profile) == nil)
        response["sessions"] = [login("user", "team", active: true)]
        #expect(MainLogin.match(response, profile: profile) != nil)
    }
}

@MainActor private final class MainLoginFixture: CodexChannel {
    var calls: [String] = []
    override func request(_ method: String, _ params: JSON = [:], timeout: Int = 18) async throws -> JSON {
        calls.append(method)
        switch method {
        case "account/read":
            return ["account": ["type": "chatgpt"], "userId": "user",
                    "workspaceRouting": ["chatgptAccountId": "team"]]
        case "accountSession/list": return ["supportsChatgptAccountSwitching": false, "sessions": []]
        case "account/login/start": return ["type": "chatgpt"]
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
        let chosen = try await fixture.selectMainMember([other, active], replacing: nil, open: nil, validate: { _ in })
        #expect(chosen.id == active.id)
        #expect(fixture.calls == ["account/read"])
        do {
            _ = try await fixture.selectMainMember([other], replacing: active, open: nil, validate: { _ in })
            Issue.record("Missing login must prevent unattended rotation")
        } catch CodexIssue.localLogin {}
        #expect(fixture.calls == ["account/read", "accountSession/list"])
        _ = try await fixture.startMainLogin(sessions: ["supportsChatgptAccountSwitching": false])
        #expect(fixture.calls.last == "account/login/start")
        #expect(!fixture.calls.contains("accountSession/add"))
        _ = try await fixture.startMainLogin(sessions: ["supportsChatgptAccountSwitching": true])
        #expect(Array(fixture.calls.suffix(2)) == ["accountSession/add", "account/login/start"])
    }
}

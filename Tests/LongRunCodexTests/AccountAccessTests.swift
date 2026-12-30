import Foundation
import Testing
import LongRunCore
@testable import LongRunCodex

struct AccountAccessTests {
    @Test func platformCredentialsAreBoundedAndRedacted() throws {
        let fixture = "sk-" + String(repeating: "x", count: 40)
        let key = try PlatformKey(fixture, allowJSON: false)
        for field in ["OPENAI_API_KEY", "apiKey", "token"] {
            let data = try JSONEncoder().encode([field: fixture])
            let json = String(decoding: data, as: UTF8.self)
            #expect(try PlatformKey(json, allowJSON: true).fingerprint == key.fingerprint)
            #expect(throws: CodexIssue.invalidKey) { try PlatformKey(json, allowJSON: false) }
        }
        #expect(String(describing: key) == "<API Key>")
        #expect(String(reflecting: key) == "<API Key>")
        #expect(!key.fingerprint.contains(fixture))
        for input in [
            "", "session", "abc.def.ghi", "sk-short", fixture + "\n" + fixture,
            #"{"access_token":"not-an-api-token"}"#, #"{"tokens":{"refresh_token":"none"}}"#,
            #"{"apiKey":"\#(fixture)","extra":"no"}"#,
            fixture + String(repeating: "x", count: 9000),
        ] {
            #expect(throws: CodexIssue.invalidKey) { try PlatformKey(input, allowJSON: true) }
        }
    }

    @Test @MainActor func onlyOfficialLoginOriginsArePresented() {
        for valid in ["https://auth.openai.com/oauth/authorize", "https://chatgpt.com/auth/example"] {
            #expect(CodexConnection.loginURL(valid) != nil)
        }
        for invalid in [
            "http://auth.openai.com", "https://auth.openai.com.invalid/", "https://a@chatgpt.com/",
            "https://chatgpt.com:4443", "file:///test",
        ] {
            #expect(CodexConnection.loginURL(invalid) == nil)
        }
    }

    @Test @MainActor func linkedAccessRejectsAllMutationsBeforeTransport() async throws {
        let channel = CodexChannel(stream: Stdio(configure: Process()), readOnly: true)
        defer { channel.close() }
        for method in [
            "account/login/start", "account/logout", "thread/list", "config/read",
            "account/read", "turn/start", "turn/steer", "turn/interrupt", "thread/resume", "thread/sample",
            "thread/queue/add", "thread/queue/start", "thread/queue/update", "thread/queue/delete",
            "thread/queue/reorder", "thread/goal/set", "thread/inject_items",
        ] {
            do {
                _ = try await channel.request(method)
                Issue.record("Unexpected request")
            } catch { #expect((error as? CodexIssue) == .ownership) }
        }
        do {
            _ = try await channel.request("account/read", ["refreshToken": true])
            Issue.record("Unexpected refresh")
        } catch { #expect((error as? CodexIssue) == .ownership) }
        do {
            _ = try await channel.request("account/rateLimits/read", ["threadId": "fixture"])
            Issue.record("Unexpected thread access")
        } catch { #expect((error as? CodexIssue) == .ownership) }
    }

    /// Responses are synthetic and exchanged over local pipes only. No Codex
    /// binary or credentials are needed to exercise the real framing and parser.
    @Test @MainActor func linkedSnapshotsVerifyIdentityBeforeAndAfterTheRead() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.arguments = [
            "-c",
            #"""
            while IFS= read -r line; do
              case "$line" in
                *'"method":"initialized"'*) continue ;;
                *'"method":"initialize"'*) data='{"codexHome":"/fixture"}' ;;
                *'"method":"account'*'rateLimits'*'/read"'*)
                  data='{"accountId":"fixture-space","ordinaryUsageAllowed":true,"rateLimits":{"primary":{"usedPercent":24,"windowDurationMins":300},"secondary":{"usedPercent":49,"windowDurationMins":10080}}}' ;;
                *'"method":"account'*'/read"'*)
                  data='{"userId":"fixture-user","account":{"type":"chatgpt","planType":"plus"},"workspaceRouting":{"chatgptAccountId":"fixture-space"}}' ;;
                *) exit 1 ;;
              esac
              n=$((n+1))
              printf '{"id":%d,"result":%s}\n' "$n" "$data"
            done
            """#,
        ]
        let channel = CodexChannel(stream: Stdio(configure: process), readOnly: true)
        defer { channel.close(); if process.isRunning { process.terminate() } }
        try process.run()
        try await channel.initialize(home: URL(fileURLWithPath: "/fixture"), store: nil)
        let profile = try await channel.linkedSnapshot(name: "本机账号", matching: nil)
        #expect(profile.source == .linkedCodex)
        #expect(profile.current(at: Date())?.limiting?.remaining == 51)
        #expect(profile.owner != "fixture-user")
        #expect(profile.account != "fixture-space")
        let again = try await channel.linkedSnapshot(name: "账号", matching: profile)
        #expect(again.id == profile.id && again.name == profile.name)
        var changed = Profile(owner: "other", account: profile.account, name: "different")
        changed.source = .linkedCodex
        do {
            _ = try await channel.linkedSnapshot(name: "账号", matching: changed)
            Issue.record("A different user should not replace a linked identity")
        } catch { #expect((error as? CodexIssue) == .identity) }
        // Forgetting a linked account is local, including on a machine without Codex installed.
        try await Accounts().remove(id: profile.id, account: profile)
    }
}

extension AccountAccessTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    @MainActor func isolatedOfficialAPIKeyReceiptAndLogout() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = try ProfileHome(id: UUID(), testingIn: root)
        guard home.test, home.store == "file" else { throw CodexIssue.isolated }
        let backend = try await Backend(home, installation: Installation.checked(), standby: true, apiKey: true)
        do {
            try await backend.ready()
            let session = try CodexConnection(standby: backend)
            defer { session.close() }
            try await session.connect()
            guard try await session.isSignedOut() else { throw CodexIssue.ownership }
            let result = try await session.request(
                "account/login/start",
                [
                    "type": "apiKey", "apiKey": "sk-test-" + UUID().uuidString,
                ])
            #expect(result["type"] as? String == "apiKey")
            #expect(try await session.hasAPIKey())
            _ = try await session.request("account/logout")
            #expect(try await session.isSignedOut())
            session.close()
            await backend.stop()
        } catch {
            await backend.stop()
            throw error
        }
    }
}

extension AccountAccessTests {
    @Test func localHistoryUsesRecencyAndIgnoresChildThreads() throws {
        let identity = try Identity(["userId": "fixture", "account": ["type": "chatgpt"]])
        var row: JSON = ["id": UUID().uuidString, "cwd": "/test/Project", "source": "vscode",
                         "createdAt": 1.0, "updatedAt": 90.0, "recencyAt": 30.0,
                         "name": "Example", "ephemeral": false, "status": ["type": "notLoaded"]]
        let item = try #require(RecentThread(row, identity: identity))
        #expect(item.recent.timeIntervalSince1970 == 30)
        #expect(item.project == "Project")
        #expect(item.observation == nil)
        row["recencyAt"] = nil
        let changed = try #require(RecentThread(row, identity: identity, turn: ["id": "last", "status": "completed"]))
        #expect(changed.recent.timeIntervalSince1970 == 90)
        #expect(changed.observation?.activity == .ended)
        row["parentThreadId"] = "parent"
        #expect(RecentThread(row, identity: identity) == nil)
    }
}

extension AccountAccessTests {
    @MainActor @Test func catalogRemovalFallback() throws {
        #expect(Accounts.canForget(.identity))
        #expect(Accounts.canForget(.rejected))
        #expect(!Accounts.canForget(.ownership))
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = try ProfileHome(id: UUID(), testingIn: root)
        let other = try ProfileHome(id: UUID(), testingIn: root)
        let auth = profile.home.appending(path: "auth.json")
        let untouched = other.home.appending(path: "auth.json")
        try Data("test".utf8).write(to: auth)
        try Data("other".utf8).write(to: untouched)
        var keys = [String]()
        let result = try Accounts.clearLocal(profile) { keys.append($0); return true }
        #expect(result == .local)
        #expect(keys.count == 1 && keys[0].hasPrefix("cli|") && keys[0].count == 20)
        #expect(!FileManager.default.fileExists(atPath: auth.path))
        #expect(try Data(contentsOf: untouched) == Data("other".utf8))
        let denied = try Accounts.clearLocal(profile) { _ in false }
        #expect(denied == .unconfirmed)
        let lease = try FileLease(other.lock)
        defer { withExtendedLifetime(lease) {} }
        do {
            _ = try Accounts.clearLocal(other) { _ in Issue.record("busy profile"); return true }
            Issue.record("expected busy lease")
        } catch StorageError.busy {}
        #expect(FileManager.default.fileExists(atPath: untouched.path))
    }
}

extension AccountAccessTests {
    @MainActor @Test func onlyAuthenticationFailuresTriggerRenewal() {
        #expect(CodexChannel.authenticationFailed(["data": ["httpStatusCode": 401]]))
        #expect(CodexChannel.authenticationFailed(["message": "HTTP 401 Unauthorized"]))
        #expect(!CodexChannel.authenticationFailed(["message": "request timeout"]))
        #expect(!CodexChannel.authenticationFailed(["code": 429]))
        #expect(!CodexChannel.authenticationFailed(["message": "403 Forbidden"]))
    }

    @MainActor @Test(arguments: ["success", "revoked", "changed", "timeout"])
    func managedLoginRetriesOnceAndRechecksIdentity(_ mode: String) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.environment = ["MODE": mode]
        process.arguments = ["-c", #"""
            while IFS= read -r line; do
              reply=result
              case "$line" in
                *'"method":"initialized"'*) continue ;;
                *'"method":"initialize"'*) data='{"codexHome":"/fixture"}' ;;
                *'"method":"account'*'rateLimits'*'/read"'*)
                  if [ "$MODE" = timeout ]; then
                    reply=error; data='{"message":"timeout"}'
                  elif [ -z "$renewed" ] || [ "$MODE" = revoked ]; then
                    reply=error; data='{"code":401}'
                  else
                    data='{"accountId":"A","ordinaryUsageAllowed":true,"rateLimits":{"primary":{"usedPercent":24,"windowDurationMins":300}}}'
                  fi ;;
                *'"method":"account'*'/read"'*)
                  data='{"userId":"user","account":{"type":"chatgpt","planType":"plus"},"workspaceRouting":{"chatgptAccountId":"A"}}'
                  case "$line" in
                    *'"refreshToken":true'*)
                      [ -z "$renewed" ] && [ "$MODE" != timeout ] || exit 1
                      renewed=1
                      if [ "$MODE" = changed ]; then
                        data='{"userId":"user","account":{"type":"chatgpt"},"workspaceRouting":{"chatgptAccountId":"B"}}'
                      fi ;;
                  esac ;;
                *) exit 1 ;;
              esac
              n=$((n+1))
              printf '{"id":%d,"%s":%s}\n' "$n" "$reply" "$data"
            done
            """#]
        let channel = CodexChannel(stream: Stdio(configure: process), readOnly: false)
        defer { channel.close(); if process.isRunning { process.terminate() } }
        try process.run()
        try await channel.initialize(home: URL(fileURLWithPath: "/fixture"), store: nil)
        let profile = Profile(owner: PrivateFiles.fingerprint("user"), account: PrivateFiles.fingerprint("A"), name: "")
        do {
            let result = try await channel.refreshReading(profile, requireModel: false)
            #expect(mode == "success" && result.reading.account == profile.account)
        } catch let issue as CodexIssue {
            let expected: [String: CodexIssue] = ["revoked": .login, "changed": .identity, "timeout": .rejected]
            #expect(expected[mode] == issue)
        }
    }
}

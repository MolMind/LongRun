import Foundation
import Testing
import LongRunCore
@testable import LongRunCodex

struct DecodingTests {
    @Test func passiveLookupNeverCreatesMissingProfileOrWorkspace() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        #expect(throws: StorageError.unsafePath) { try ProfileHome(id: id, testingIn: root, createIfMissing: false) }
        #expect(!FileManager.default.fileExists(atPath: root.path))
        let created = try ProfileHome(id: id, testingIn: root)
        let existing = try ProfileHome(id: id, testingIn: root, createIfMissing: false)
        #expect(existing.folder == created.folder)
        try FileManager.default.removeItem(at: created.work)
        #expect(throws: StorageError.unsafePath) { try ProfileHome(id: id, testingIn: root, createIfMissing: false) }
        #expect(!FileManager.default.fileExists(atPath: created.work.path))
    }

    @Test func originsNotTitles() {
        let date = Date()
        let threadID = UUID().uuidString
        let thread: JSON = [
            "id": threadID, "name": "相同标题", "source": "vscode",
            "parentThreadId": NSNull(), "attachedToThreadId": NSNull(), "forkedFromId": NSNull(),
            "ephemeral": false, "originator": "Codex Desktop", "cwd": "/fixture",
            "createdAt": date.timeIntervalSince1970,
        ]
        #expect(ThreadDecoder.belongsToApp(thread, since: date))
        #expect(!ThreadDecoder.belongsToApp(thread, since: date + 20))
        let isolatedThread = thread.merging(["originator": "longrun"]) { _, new in new }
        #expect(ThreadDecoder.belongsToApp(isolatedThread, since: date, isolated: true))
        #expect(!ThreadDecoder.belongsToApp(isolatedThread, since: date))
        let target = Target(environment: .isolated(UUID()), host: "host", account: "account",
                            workspace: PrivateFiles.fingerprint("/fixture"), thread: threadID)
        #expect(ThreadDecoder.matches(thread, target: target))
        #expect(!ThreadDecoder.matches(thread.merging(["cwd": "/different"]) { _, new in new }, target: target))
        #expect(!ThreadDecoder.matches(thread.merging(["id": UUID().uuidString]) { _, new in new }, target: target))
        for patch: JSON in [
            ["source": "cli"], ["source": "exec"], ["originator": "other"], ["parentThreadId": "id"],
            ["forkedFromId": "id"], ["ephemeral": true], ["attachedToThreadId": "id"], ["cwd": ""],
        ] {
            #expect(!ThreadDecoder.belongsToApp(thread.merging(patch) { _, new in new }, since: date))
        }
    }
    @Test func activeIsNotSufficientAndClientMessageLinksTheReceipt() {
        let turn: JSON = ["status": "failed", "completedAt": 42.0, "error": ["codexErrorInfo": "usageLimitExceeded"]]
        #expect(ThreadDecoder.activity(["type": "active"], turn: turn) == .activeUnverified)
        #expect(
            ThreadDecoder.activity(["type": "active", "activeFlags": ["waitingOnApproval"]], turn: turn) == .approval)
        #expect(ThreadDecoder.activity(["type": "idle"], turn: turn) == .exhausted(willRetry: false, terminal: true))
        #expect(
            ThreadDecoder.activity(["type": "systemError"], turn: turn) == .exhausted(willRetry: false, terminal: true))
        var ambiguous = turn
        ambiguous["completedAt"] = nil
        #expect(ThreadDecoder.activity(["type": "systemError"], turn: ambiguous) == .unknown)
        #expect(ThreadDecoder.activity(["type": "active"], turn: turn) == .activeUnverified)
        let id = UUID()
        #expect(ThreadDecoder.receipt(["clientTurnId": id.uuidString], matching: id) == nil)
        #expect(
            ThreadDecoder.receipt(["items": [["type": "userMessage", "clientId": id.uuidString]]], matching: id) == id)
        #expect(
            ThreadDecoder.receipt(["items": [["type": "agentMessage", "clientId": id.uuidString]]], matching: id) == nil
        )
    }
    @Test func p3TenReadsPerProfileAndNoSharedDoubleCounting() throws {
        let date = Date()
        for user in ["test-a", "test-b"] {
            let identity = try Identity([
                "userId": user, "account": ["type": "chatgpt"], "workspaceRouting": ["chatgptAccountId": user],
            ])
            for i in 0..<10 {
                let bucket: JSON = [
                    "limitId": "codex", "primary": ["usedPercent": i, "windowDurationMins": 300],
                    "secondary": ["usedPercent": 45, "windowDurationMins": 10080],
                ]
                let response: JSON = [
                    "accountId": user, "rateLimits": bucket,
                    "rateLimitsByLimitId": ["codex": bucket], "ordinaryUsageAllowed": i < 8 ? true : NSNull() as Any,
                ]
                let limits = try JSONDecoder().decode(
                    Limits.self, from: JSONSerialization.data(withJSONObject: response))
                let reading = try limits.read(for: identity, at: date)
                #expect(reading.windows.count == 2)
                #expect(reading.limiting?.remaining == 55)
                #expect(reading.usable(at: date, for: reading.account) == (i < 8))
            }
        }
    }
}

extension DecodingTests {
    @Test func p3SpendingCapAndSharedLimits() throws {
        let identity = try Identity(["userId": "u", "account": ["type": "chatgpt"]])
        let now = Date()
        let first: JSON = [
            "limitId": "codex", "primary": ["usedPercent": 10, "windowDurationMins": 300],
            "individualLimit": ["limit": "unlimited", "remainingPercent": 100, "resetsAt": 0] as JSON,
        ]
        let other: JSON = [
            "limitId": "special", "limitName": "测试模型",
            "primary": ["usedPercent": 32, "windowDurationMins": 300],
            "individualLimit": ["limit": "35.00", "remainingPercent": 0, "resetsAt": now.timeIntervalSince1970 + 120]
                as JSON,
            "rateLimitReachedType": "workspace_member_usage_limit_reached",
        ]
        let raw: JSON = [
            "accountId": "u", "ordinaryUsageAllowed": true, "rateLimits": first,
            "rateLimitsByLimitId": ["codex": first, "special": other],
        ]
        let doc = try JSONDecoder().decode(Limits.self, from: JSONSerialization.data(withJSONObject: raw))
        let reading = try doc.read(for: identity, at: now)
        #expect(reading.windows.count == 3)
        #expect(reading.limiting?.title == "测试模型 · 个人用量上限")
        #expect(reading.shared)
        #expect(!reading.usable(at: now, for: reading.account))
        var conflict = raw
        conflict["rateLimits"] = ["limitId": "codex", "primary": ["usedPercent": 0]] as JSON
        let broken = try JSONDecoder().decode(Limits.self, from: JSONSerialization.data(withJSONObject: conflict))
        #expect(throws: CodexIssue.self) { try broken.read(for: identity, at: now) }
    }
}

extension DecodingTests {
    @Test func p2ReportDropsSecretsAndDoesNotFollowInstructionsSymlinks() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = try ProfileHome(id: UUID(), testingIn: root)
        #expect(EnvironmentReport.hasInstructions(in: profile) == false)
        let protected = profile.folder.appending(path: "private-test")
        try PrivateFiles.write(Data("fixture".utf8), to: protected)
        try FileManager.default.createSymbolicLink(
            at: profile.work.appending(path: "AGENTS.md"), withDestinationURL: protected)
        #expect(EnvironmentReport.hasInstructions(in: profile) == nil)
        let config: JSON = [
            "model": "https://example.invalid/private-test", "approval_policy": "custom-private-test",
            "model_reasoning_effort": "high", "sandbox_mode": "read-only",
            "mcp_servers": ["private-test": ["env": ["PRIVATE": "private-test"]]],
        ]
        let skills: JSON = ["skills": [["enabled": true, "description": "private-test"] as JSON], "errors": [JSON]()]
        let report = EnvironmentReport.decode(config, skills: skills, instructions: nil)
        #expect(report.model == nil && report.approval == nil)
        #expect(report.sandbox == "只读" && report.effort == "高")
        #expect(report.enabledSkills == 1 && report.configuredServers == 1)
        #expect(!String(describing: report).contains("private-test"))
    }
}

extension DecodingTests {
    @Test func p3bUnclearSharingAndMissingQuotaBuckets() throws {
        let date = Date()
        let primary: JSON = ["limitId": "codex", "primary": ["usedPercent": 10, "windowDurationMins": 300]]
        let data: JSON = ["accountId": "u", "ordinaryUsageAllowed": true, "rateLimits": primary]
        let complete = try JSONDecoder().decode(Limits.self, from: JSONSerialization.data(withJSONObject: data))
        for plan in ["team", "unknown", "business", "plus"] {
            let identity = try Identity(["userId": "u", "account": ["type": "chatgpt", "planType": plan]])
            let reading = try complete.read(for: identity, at: date)
            #expect(reading.shared == (plan != "plus"))
        }
        var partial = data
        partial["rateLimitsByLimitId"] = ["codex": primary, "extra": ["limitId": "extra"] as JSON]
        let incomplete = try JSONDecoder().decode(Limits.self, from: JSONSerialization.data(withJSONObject: partial))
        let identity = try Identity(["userId": "u", "account": ["type": "chatgpt"]])
        let reading = try incomplete.read(for: identity, at: date)
        #expect(reading.allowed == nil && reading.shared)
        #expect(!reading.usable(at: date, for: reading.account))
    }
}

extension DecodingTests {
    @Test func resetCountsFollowTheServerIncludingZeroAndMissingValues() throws {
        let identity = try Identity(["userId": "u", "account": ["type": "chatgpt"]])
        let cases: [(Any?, Int?)] = [
            (["availableCount": 7, "credits": []] as JSON, 7),
            (["availableCount": 0], 0), (nil, nil), (NSNull(), nil),
            (["availableCount": -1], nil), (["availableCount": "bad"], nil), (false, nil),
        ]
        var history = UsageHistory()
        for (index, entry) in cases.enumerated() {
            var raw: JSON = ["accountId": "u", "rateLimits": ["primary": ["usedPercent": 20]]]
            raw["rateLimitResetCredits"] = entry.0
            let limits = try JSONDecoder().decode(Limits.self, from: JSONSerialization.data(withJSONObject: raw))
            let reading = try limits.read(for: identity, at: Date(timeIntervalSince1970: Double(index)))
            history.append(reading)
            #expect(history.last?.resetCredits == entry.1)
            #expect(reading.limiting?.remaining == 80)
            let stored = try JSONEncoder().encode(reading)
            #expect(try JSONDecoder().decode(Reading.self, from: stored) == reading)
        }
    }
}

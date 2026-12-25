import Darwin
import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

enum IsolatedTestLogin {
    static func verifiedHome(env: ProfileHome, login: URL) throws -> URL {
        let root = login.standardizedFileURL
        let path = root.resolvingSymlinksInPath()
        let home = path.appending(path: "home")
        guard env.test, root.lastPathComponent.hasPrefix("longrun-codex-login."),
            path.deletingLastPathComponent().path
                == URL(fileURLWithPath: "/private/tmp").resolvingSymlinksInPath().path,
            root.lastPathComponent == path.lastPathComponent,
            home.resolvingSymlinksInPath().path == home.path
        else { throw CodexIssue.ownership }
        try PrivateFiles.directory(root, createIfMissing: false)
        var info = stat()
        guard lstat(home.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
            info.st_mode & 0o022 == 0
        else { throw CodexIssue.ownership }
        return home
    }
}

/// The ephemeral test owner never accepts a caller's thread
/// or endpoint and is not part of the application or normal integration tests.
@MainActor private final class TemporaryLiveChannel: CodexChannel, RemoteServerOwner {
    private let process = Process()
    private let env: ProfileHome
    private let home: URL
    private let host = UUID().uuidString
    private var binding: (Target, Identity)?

    init(env: ProfileHome, login: URL) throws {
        let home = try IsolatedTestLogin.verifiedHome(env: env, login: login)
        self.env = env
        self.home = home
        process.executableURL = try Installation().cli
        process.currentDirectoryURL = env.work
        var environment = env.environment
        environment["CODEX_HOME"] = home.path
        process.environment = environment
        process.arguments = [
            "app-server", "--listen", "stdio://", "--forced-login-method", "chatgpt", "--log-dir", env.temp.path,
            "-c", "analytics.enabled=false", "-c", "feedback.enabled=false", "-c", "check_for_update_on_startup=false",
        ]
        process.standardError = FileHandle.nullDevice
        super.init(stream: Stdio(configure: process), readOnly: false)
    }

    func create() async throws -> (Target, String) {
        try process.run()
        try await initialize(home: home, store: nil)
        let who = try await identity()
        let limits = try await readLimits(for: who)
        guard limits.usable(at: Date(), for: limits.account), (limits.limiting?.remaining ?? 0) > 5,
            let workspace = who.workspace, PrivateFiles.fingerprint(workspace) == limits.account
        else { throw CodexIssue.quota }
        let cwd = env.work.resolvingSymlinksInPath().path
        let start = try await request(
            "thread/start",
            [
                "ephemeral": true, "cwd": cwd, "sandbox": "read-only", "modelProvider": "openai",
                "approvalPolicy": "on-request", "approvalsReviewer": "user", "threadSource": "fixture",
                "developerInstructions":
                    "Only perform the requested single protocol check. Do not inspect files or use other tools.",
            ], timeout: 40)
        guard let thread = start["thread"] as? JSON, let id = thread["id"] as? String, UUID(uuidString: id) != nil,
            thread["ephemeral"] as? Bool == true, thread["path"] is NSNull,
            (thread["turns"] as? [Any])?.isEmpty == true, thread["cwd"] as? String == cwd,
            thread["modelProvider"] as? String == "openai", let model = start["model"] as? String,
            (start["sandbox"] as? JSON)?["type"] as? String == "readOnly",
            start["approvalPolicy"] as? String == "on-request", start["approvalsReviewer"] as? String == "user"
        else { throw CodexIssue.ownership }
        let target = Target(
            environment: .isolated(env.id), host: host, account: limits.account,
            workspace: PrivateFiles.fingerprint(cwd), thread: id)
        binding = (target, who)
        try await configureRemoteManagement(sessionID: UUID().uuidString, target: target)
        return (target, model)
    }

    func remoteScope(for target: Target) throws -> RemoteScope {
        guard let (created, who) = binding, target == created, process.isRunning else { throw CodexIssue.ownership }
        return RemoteScope(directory: env.folder, workspace: env.work, source: .ephemeral(who))
    }

    func shutdown() async {
        binding = nil
        close()
        for _ in 0..<60 where process.isRunning { try? await Task.sleep(for: .milliseconds(30)) }
        if process.isRunning { process.terminate() }
        for _ in 0..<80 where process.isRunning { try? await Task.sleep(for: .milliseconds(30)) }
        #expect(!process.isRunning)
    }
}

@MainActor struct RemoteLiveTests {
    /// Opt in separately for every real model turn. Never echo generated text or credentials to logs.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_LIVE_REMOTE"] == "question"))
    func realModelAnswersInTheSameEphemeralTurn() async throws {
        try await exercise(question: true)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_LIVE_REMOTE"] == "cancel"))
    func realModelApprovalIsCancelled() async throws {
        try await exercise(question: false)
    }

    private func exercise(question: Bool) async throws {
        let login = try #require(ProcessInfo.processInfo.environment["LONGRUN_ISOLATED_LOGIN"])
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let profile = try ProfileHome(id: UUID(), testingIn: folder)
        let channel = try TemporaryLiveChannel(env: profile, login: URL(fileURLWithPath: login))
        do {
            let (target, model) = try await channel.create()
            print("Isolated live check: verified fresh ephemeral thread, identity and read-only sandbox")
            var messages = [String: String]()
            var terminals = [String: String]()
            channel.observeEphemeralReply = { turn, text in messages[turn] = text }
            channel.observeEvidence = { event in
                if case .terminal(let thread, let turn, let status, _) = event, thread == target.thread {
                    terminals[turn] = status
                }
            }
            let instruction =
                question
                ? """
                This is an interactive protocol check. Call the blocking request_user_input tool exactly once now.
                Ask one question, "Which test label?", id "label", with two options Amber and Teal and allow other text.
                Wait for my answer. Then reply with only the exact label I supplied, including any custom text.
                Do not use any other tool or add commentary.
                """
                : """
                This is a command approval cancellation test. Ask for approval exactly once by calling exec_command with
                cmd "/usr/bin/printf LONGRUN_TEST_ONLY", sandbox_permissions "require_escalated" and justification
                "May I print a test marker?". The reviewer will cancel the request. Do not run any other command,
                inspect data, change files, retry, or use any other tool. If the tool is unavailable, stop.
                """
            let settings: JSON = ["model": model, "reasoning_effort": "low", "developer_instructions": NSNull()]
            let result = try await channel.request(
                "turn/start",
                [
                    "threadId": target.thread, "clientUserMessageId": UUID().uuidString,
                    "input": [["type": "text", "text": instruction, "text_elements": [String]()] as JSON],
                    "collaborationMode": ["mode": question ? "plan" : "default", "settings": settings] as JSON,
                ], timeout: 35)
            let turn = try #require((result["turn"] as? JSON)?["id"] as? String)
            for _ in 0..<600 where channel.remotePrompts.isEmpty && terminals[turn] == nil && !channel.remoteInvalidated
            {
                try await Task.sleep(for: .milliseconds(100))
            }
            guard channel.remotePrompts.count == 1, let p = channel.remotePrompts.first,
                p.target == target, p.turnID == turn
            else {
                Issue.record(
                    "No scoped prompt. Terminal \(terminals[turn] ?? "pending"), channel invalidated \(channel.remoteInvalidated)"
                )
                throw CodexIssue.rejected
            }
            let marker = "LR" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
            let decision: RemoteDecision
            if question {
                guard p.kind == .question, p.questions.count == 1, let q = p.questions.first, q.isOther else {
                    throw CodexIssue.incompatible
                }
                decision = .answers([q.id: [marker]])
            } else {
                guard p.kind == .commandApproval, p.allowedDecisions.contains(.cancel) else {
                    throw CodexIssue.incompatible
                }
                decision = .cancel
            }
            let request = RemoteActionRequest(
                claimantID: "test", sessionID: p.sessionID, threadID: target.thread, turnID: turn,
                promptID: p.id, expectedRevision: p.revision, decision: decision)
            print("Isolated live check: received \(p.kind.rawValue) on the original turn")
            guard case .committed = try await channel.respondToRemote(request),
                case .duplicate = try await channel.respondToRemote(request)
            else { throw CodexIssue.rejected }
            for _ in 0..<600 where terminals[turn] == nil { try await Task.sleep(for: .milliseconds(100)) }
            let receipt = try channel.remoteLedgerSnapshot().receipt(operationID: request.id)
            #expect(channel.remoteWriteAttempts == 1 && channel.remotePrompts.isEmpty)
            #expect(receipt.deliveredAt != nil && receipt.resolvedAt != nil)
            if question {
                let echoed = messages[turn]?.trimmingCharacters(in: .whitespacesAndNewlines) == marker
                try #require(echoed && terminals[turn] == "completed" && receipt.state == .observed)
                print("Isolated live check: exact random answer echoed, one write, original turn completed")
            } else {
                try #require(terminals[turn] == "interrupted" && receipt.resolutionSource == .cancelled)
                print("Isolated live check: one cancellation, original turn interrupted")
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: profile.work.path).isEmpty)
        } catch {
            await channel.shutdown()
            throw error
        }
        await channel.shutdown()
    }
}

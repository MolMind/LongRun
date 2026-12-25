import AppKit
import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

/// One opt-in, test-owned server. The GUI stays running and is never used as a write transport.
/// Only fresh thread IDs returned by this server can be delegated to a second connection.
@MainActor private final class StoredTestServer {
    let process = Process()
    let env: ProfileHome
    let home: URL
    let work: URL
    let endpoint: Endpoint
    let loginPID: pid_t
    let desktopLaunch: TimeInterval
    private var created = Set<String>()
    private var links = [CodexChannel]()
    private(set) var terminalByTurn = [String: String]()
    private var turns = [String: String]()

    init(env: ProfileHome, login: URL) throws {
        let home = try IsolatedTestLogin.verifiedHome(env: env, login: login)
        let root = home.deletingLastPathComponent()
        let lines = try String(contentsOf: root.appending(path: "launch-result.txt"), encoding: .utf8)
            .split(separator: "\n")
        guard lines.count == 3, lines[0].hasPrefix("root="), lines[1].hasPrefix("pid="),
            lines[2].hasPrefix("launched="),
            URL(fileURLWithPath: String(lines[0].dropFirst(5))).resolvingSymlinksInPath().path == root.path,
            let pid = pid_t(lines[1].dropFirst(4)), let launch = TimeInterval(lines[2].dropFirst(9)),
            let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == Installation.bundleID,
            !app.isTerminated, let date = app.launchDate, abs(date.timeIntervalSince1970 - launch) < 0.001
        else { throw CodexIssue.ownership }
        loginPID = pid
        desktopLaunch = launch
        self.env = env
        self.home = home
        work = try PrivateFiles.directory(env.folder.appending(path: "LongRun-Validation"))
        let cli = try Installation().cli
        let socketID = UUID()
        let socketDir = try PrivateFiles.directory(Endpoint.socketRoot(socketID))
        var environment = env.environment
        environment["CODEX_HOME"] = home.path
        process.executableURL = cli
        process.currentDirectoryURL = work
        process.environment = environment
        process.arguments = [
            "app-server", "--listen", "unix://" + socketDir.appending(path: "control").path,
            "--forced-login-method", "chatgpt", "--log-dir", env.temp.path,
            "-c", "analytics.enabled=false", "-c", "feedback.enabled=false", "-c", "check_for_update_on_startup=false",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch {
            try? FileManager.default.removeItem(at: socketDir)
            throw error
        }
        endpoint = Endpoint(instance: UUID(), pid: process.processIdentifier, socketID: socketID)
    }

    var active: Bool {
        guard process.isRunning, endpoint.validSocket(),
            let app = NSRunningApplication(processIdentifier: loginPID), !app.isTerminated,
            let started = app.launchDate, app.bundleIdentifier == Installation.bundleID
        else { return false }
        return abs(started.timeIntervalSince1970 - desktopLaunch) < 0.001
    }

    func connect() async throws -> CodexChannel {
        try await SessionCheck.wait("private App Server socket") { self.active }
        let link = try CodexChannel(endpoint: endpoint)
        links.append(link)
        link.observeEvidence = { [weak self] evidence in
            guard let self, case .terminal(let thread, let turn, let status, _) = evidence,
                self.created.contains(thread)
            else { return }
            self.terminalByTurn[turn] = status
        }
        try await link.initialize(home: home, store: nil)
        return link
    }

    func track(_ thread: Target, turn: String) { turns[thread.thread] = turn }

    // macOS may report the same private temp directory as /var or /private/var.
    // Match only that exact alias and require the directory to be private and still present.
    func ownsWorkspace(_ value: Any?) -> Bool {
        let cwd = work.resolvingSymlinksInPath().path
        guard let raw = value as? String,
            raw == cwd || (cwd.hasPrefix("/var/") && raw == "/private" + cwd)
        else { return false }
        let directory = URL(fileURLWithPath: raw, isDirectory: true)
        return directory.resolvingSymlinksInPath().path == cwd
            && (try? PrivateFiles.directory(directory, createIfMissing: false)) != nil
    }

    func create(_ link: CodexChannel, identity: Identity, label: String, requestedModel: String? = nil) async throws
        -> (Target, String)
    {
        guard active, created.count < 2, try await link.identity() == identity, let account = identity.workspace else {
            throw CodexIssue.ownership
        }
        let cwd = work.resolvingSymlinksInPath().path
        var settings: JSON = [
            "cwd": cwd, "ephemeral": false, "sandbox": "read-only", "approvalPolicy": "on-request",
            "approvalsReviewer": "user", "modelProvider": "openai", "threadSource": "fixture",
            "developerInstructions":
                "Only perform the requested protocol check. Do not inspect files or use other tools.",
        ]
        if let requestedModel {
            let models = try await link.request("model/list", ["limit": 50, "includeHidden": false])
            guard (models["data"] as? [JSON])?.contains(where: { $0["id"] as? String == requestedModel }) == true
            else { throw CodexIssue.incompatible }
            settings["model"] = requestedModel
            settings["allowProviderModelFallback"] = false
        }
        let response = try await link.request("thread/start", settings, timeout: 40)
        guard let row = response["thread"] as? JSON, let id = row["id"] as? String, UUID(uuidString: id) != nil,
            ownsWorkspace(row["cwd"]), row["ephemeral"] as? Bool == false,
            row["modelProvider"] as? String == "openai",
            (row["turns"] as? [Any])?.isEmpty == true, let model = response["model"] as? String,
            requestedModel == nil || model == requestedModel,
            response["approvalPolicy"] as? String == "on-request", response["approvalsReviewer"] as? String == "user",
            (response["sandbox"] as? JSON)?["type"] as? String == "readOnly", created.insert(id).inserted
        else { throw CodexIssue.ownership }
        print("Session audit: created \(label) suffix=\(id.suffix(8)) persistent=true provider=openai sandbox=readOnly")
        return (
            Target(
                environment: .isolated(env.id), host: endpoint.instance.uuidString,
                account: PrivateFiles.fingerprint(account), workspace: PrivateFiles.fingerprint(cwd), thread: id), model
        )
    }

    func join(_ target: Target, identity: Identity) async throws -> CodexChannel {
        guard active, created.contains(target.thread) else { throw CodexIssue.ownership }
        let link = try StoredTestLink(server: self, target: target, who: identity)
        links.append(link)
        try await link.initialize(home: home, store: nil)
        try await link.configureRemoteManagement(sessionID: target.id, target: target)
        return link
    }

    /// A restart can only transfer a completed test thread in memory from its creator.
    /// Never accept a thread ID, transcript or workspace from the environment.
    func recover(
        _ t: Target, last: String, from prior: StoredTestServer, as who: Identity, model: String,
        using link: CodexChannel
    ) async throws -> Target {
        let cwd = work.resolvingSymlinksInPath().path
        guard !prior.process.isRunning, prior.created.contains(t.thread), prior.turns[t.thread] == last,
            prior.terminalByTurn[last] == "completed", prior.env.id == env.id, prior.work.path == work.path,
            prior.home.path == home.path, prior.loginPID == loginPID, prior.desktopLaunch == desktopLaunch, active,
            created.isEmpty, t.host == prior.endpoint.instance.uuidString, t.workspace == PrivateFiles.fingerprint(cwd),
            t.account == who.workspace.map({ PrivateFiles.fingerprint($0) }),
            try await link.identity() == who
        else { throw CodexIssue.ownership }
        print("Session audit: original process stopped, test workspace and account verified")
        try await SessionCheck.wait("account-scoped thread index after restart") {
            try await SessionCheck.entry(link, t.thread, signedIn: true) != nil
        }
        guard let row = try await SessionCheck.entry(link, t.thread, signedIn: true), ownsWorkspace(row["cwd"]),
            row["originator"] as? String == "longrun", row["ephemeral"] as? Bool == false,
            row["modelProvider"] as? String == "openai", (row["status"] as? JSON)?["type"] as? String == "notLoaded"
        else { throw CodexIssue.ownership }
        print("Session audit: original test thread found in account-scoped index")
        let result = try await link.request(
            "thread/resume",
            [
                "threadId": t.thread, "excludeTurns": true, "sandbox": "read-only", "approvalPolicy": "on-request",
                "approvalsReviewer": "user",
            ])
        print(
            "Session audit: resumed, same cwd=\(ownsWorkspace(result["cwd"])) model=\(result["model"] as? String == model) sandbox=\((result["sandbox"] as? JSON)?["type"] as? String == "readOnly")"
        )
        guard (result["thread"] as? JSON)?["id"] as? String == t.thread, ownsWorkspace(result["cwd"]),
            result["model"] as? String == model, result["modelProvider"] as? String == "openai",
            result["approvalPolicy"] as? String == "on-request", result["approvalsReviewer"] as? String == "user",
            (result["sandbox"] as? JSON)?["type"] as? String == "readOnly"
        else { throw CodexIssue.ownership }
        created.insert(t.thread)
        return Target(
            environment: .isolated(env.id), host: endpoint.instance.uuidString, account: t.account,
            workspace: t.workspace, thread: t.thread)
    }

    func shutdown() async {
        if let owner = links.first, active {
            for (thread, turn) in turns where created.contains(thread) && terminalByTurn[turn] == nil {
                _ = try? await owner.request("turn/interrupt", ["threadId": thread, "turnId": turn], timeout: 4)
            }
        }
        for link in links { link.close() }
        links.removeAll()
        if process.isRunning { process.terminate() }
        let child = process
        await Task.detached {
            for _ in 0..<100 where child.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            if child.isRunning { child.interrupt() }
            for _ in 0..<80 where child.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        }.value
        #expect(!process.isRunning)
        if !process.isRunning { try? FileManager.default.removeItem(at: Endpoint.socketRoot(endpoint.socketID)) }
    }
}

/// Authenticated stored tests can answer or cancel only. They cannot accept an approval.
@MainActor private final class StoredTestLink: CodexChannel, RemoteServerOwner {
    private weak var server: StoredTestServer?
    private let created: Target
    private let who: Identity

    init(server: StoredTestServer, target: Target, who: Identity) throws {
        self.server = server
        self.created = target
        self.who = who
        try super.init(endpoint: server.endpoint)
    }

    func remoteScope(for target: Target) throws -> RemoteScope {
        guard let server, server.active, target == created, target.host == server.endpoint.instance.uuidString,
            target.environment == .isolated(server.env.id), let account = who.workspace,
            target.account == PrivateFiles.fingerprint(account)
        else { throw CodexIssue.ownership }
        return RemoteScope(directory: server.env.folder, workspace: server.work, source: .storedTest(who))
    }
}

@MainActor struct StoredLiveTests {
    static let titleA = "LongRun 验收 A · 结果与追问"
    static let titleB = "LongRun 验收 B · 审批取消"
    static let titleC = "LongRun 验收 C · 选择与重连"
    static let titleD = "LongRun 验收 D · 异步选择"

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_LIVE_REMOTE"] == "stored"))
    func twoStoredThreadsWithIndependentRepliesAndHistory() async throws {
        try await withServer { try await verify($0) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_LIVE_REMOTE"] == "stored-choice"))
    func storedChoiceSurvivesReconnection() async throws {
        try await withServer { try await verifyChoice($0) }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_LIVE_REMOTE"] == "stored-async"))
    func asyncChoiceAfterServerRestart() async throws {
        try await withServer { try await verifyAsyncChoice($0) }
    }

    private func withServer(_ operation: @MainActor (StoredTestServer) async throws -> Void) async throws {
        let root = try #require(ProcessInfo.processInfo.environment["LONGRUN_ISOLATED_LOGIN"])
        let login = URL(fileURLWithPath: root)
        let folder = URL.temporaryDirectory.appending(path: "LongRunSessions-" + UUID().uuidString)
        let env = try ProfileHome(id: UUID(), testingIn: folder)
        let server = try StoredTestServer(env: env, login: login)
        // Preserve just the empty project directory so the user can reopen the test sessions.
        defer {
            for url in [env.temp, env.home, env.system, env.window, env.work] {
                try? FileManager.default.removeItem(at: url)
            }
        }
        do {
            try await operation(server)
        } catch {
            await server.shutdown()
            throw error
        }
        await server.shutdown()
    }

    private func quota(_ link: CodexChannel, who: Identity, label: String) async throws {
        let reading = try await link.readLimits(for: who)
        let values = reading.windows.compactMap { item -> String? in
            guard let minutes = item.minutes else { return nil }
            return "\(minutes)m=\(item.remaining)%"
        }
        print("Session audit: \(label) \(reading.checked.ISO8601Format()) remaining \(values.joined(separator: " "))")
        guard
            label != "before"
                || (reading.usable(at: Date(), for: reading.account) && (reading.limiting?.remaining ?? 0) > 5)
        else { throw CodexIssue.quota }
    }

    private func waiting(
        _ server: StoredTestServer, _ link: CodexChannel, _ t: Target, _ turnID: String, _ expected: Activity
    ) async throws {
        server.track(t, turn: turnID)
        var previous = ""
        try await SessionCheck.wait("matching \(expected) in original turn", seconds: 50) {
            let row = try await SessionCheck.metadata(link, t.thread)
            guard let status = row["status"] as? JSON else { throw CodexIssue.incompatible }
            let turns = try await link.request(
                "thread/turns/list", ["threadId": t.thread, "limit": 1, "itemsView": "notLoaded"])
            guard let turn = (turns["data"] as? [JSON])?.first, turn["id"] as? String == turnID else { return false }
            let activity = ThreadDecoder.activity(status, turn: turn)
            let snapshot =
                "\(activity) history=\(turn["status"] as? String ?? "unknown") event=\(server.terminalByTurn[turnID] ?? "pending")"
            if snapshot != previous {
                print("Session audit: \(t.thread.suffix(8)) \(snapshot)")
                previous = snapshot
            }
            if activity == expected && (expected == .answer || expected == .approval) {
                return server.terminalByTurn[turnID] == nil
            }
            guard let terminal = server.terminalByTurn[turnID] else { return false }
            guard (expected == .ended && terminal == "completed") || (expected == .stopped && terminal == "interrupted")
            else {
                throw CodexIssue.rejected
            }
            return activity == expected && turn["status"] as? String == terminal
        }
    }

    private func verifyAsyncChoice(_ server: StoredTestServer) async throws {
        let owner = try await server.connect()
        let who = try await owner.identity()
        try await quota(owner, who: who, label: "before")
        let (d, model) = try await server.create(owner, identity: who, label: "D")
        let marker = "LR" + UUID().uuidString.prefix(8) + "-"
        let text = """
            Call request_user_input_async now with exactly one question titled "Choose a color" and options ["Amber","Teal"].
            Immediately end this turn after asking. No commentary, no other tools and no sleep.
            When I answer in the next user turn, reply only with the prefix \(marker) followed by my selected color.
            """
        let client = UUID()
        let turn = try await SessionCheck.textTurn(owner, d.thread, text, client: client, mode: "plan", model: model)
        try await waiting(server, owner, d, turn, .ended)
        let first = try #require(try await SessionCheck.history(owner, d.thread).first)
        try SessionCheck.requireSingleUserMessage(first, client: client, text: text)
        guard first["id"] as? String == turn, SessionCheck.finalText(first) == nil,
            let options = SessionCheck.choices(first), options == ["Amber", "Teal"]
        else { throw CodexIssue.incompatible }
        _ = try await owner.request("thread/name/set", ["threadId": d.thread, "name": Self.titleD])
        print("Session audit: D async question recorded, two options, not counted as a result")
        await server.shutdown()
        let replacement = try StoredTestServer(env: server.env, login: server.home.deletingLastPathComponent())
        do {
            let sender = try await replacement.connect()
            print("Session audit: replacement server connected")
            let target = try await replacement.recover(
                d, last: turn, from: server, as: who, model: model, using: sender)
            let restored = try await SessionCheck.history(sender, target.thread)
            let current = try #require(restored.first)
            try SessionCheck.requireSingleUserMessage(current, client: client, text: text)
            let queue = try await sender.request("thread/queue/list", ["threadId": target.thread, "limit": 1])
            let row = try await SessionCheck.metadata(sender, target.thread)
            guard restored.count == 1, current["id"] as? String == turn, SessionCheck.choices(current) == options,
                (queue["data"] as? [JSON])?.isEmpty == true, try await sender.identity() == who,
                (row["status"] as? JSON)?["type"] as? String == "idle"
            else { throw CodexIssue.ownership }
            print("Session audit: D recovered original question from disk, different server, same account and thread")
            let selected = options[1]
            let nextClient = UUID()
            let next = try await SessionCheck.textTurn(
                sender, target.thread, selected, client: nextClient, mode: "default", model: model)
            try await waiting(replacement, sender, target, next, .ended)
            let reader = try await replacement.connect()
            guard try await reader.identity() == who else { throw CodexIssue.identity }
            let result = try await SessionCheck.history(reader, target.thread)
            guard result.count == 2, result.compactMap({ $0["id"] as? String }) == [next, turn],
                SessionCheck.choices(result[1]) == options, SessionCheck.finalText(result[1]) == nil,
                SessionCheck.finalText(result[0])?.trimmingCharacters(in: .whitespacesAndNewlines) == marker + selected
            else { throw CodexIssue.incompatible }
            try SessionCheck.requireSingleUserMessage(result[0], client: nextClient, text: selected)
            try await quota(reader, who: who, label: "after")
            print("Session audit: PASS D selected option as one new user message, exact prefix and option returned")
        } catch {
            await replacement.shutdown()
            throw error
        }
        await replacement.shutdown()
    }

    private func verifyChoice(_ server: StoredTestServer) async throws {
        let owner = try await server.connect()
        let who = try await owner.identity()
        try await quota(owner, who: who, label: "before")
        // This model exposes the blocking choice tool in plan mode on the tested CLI.
        // Only the newly created thread has this override. Leave all account defaults intact.
        let (c, model) = try await server.create(owner, identity: who, label: "C", requestedModel: "gpt-5.6-luna")
        let text = """
            This is an interactive protocol check. Call the blocking request_user_input tool exactly once now.
            Ask one question, "Which test label?", id "label", with two options Amber and Teal.
            Wait for my answer. Then reply with only the exact label I selected.
            Do not use any other tool or add commentary.
            """
        let user = UUID()
        let turn = try await SessionCheck.textTurn(owner, c.thread, text, client: user, mode: "plan", model: model)
        try await waiting(server, owner, c, turn, .answer)
        let first = try await server.join(c, identity: who)
        try await SessionCheck.wait("first question") { first.remotePrompts.count == 1 }
        let original = try #require(first.remotePrompts.first)
        try #require(original.kind == .question && original.turnID == turn && original.target == c)
        first.close()
        let second = try await server.join(c, identity: who)
        try await SessionCheck.wait("replayed question") { second.remotePrompts.count == 1 }
        let replay = try #require(second.remotePrompts.first)
        guard replay.kind == .question, replay.turnID == turn, replay.target == c, replay.id != original.id,
            replay.revision != original.revision, replay.itemID == original.itemID,
            replay.questions == original.questions,
            replay.questions.count == 1, let q = replay.questions.first, q.options.count == 2,
            let option = q.options.first(where: { $0.label.lowercased().hasPrefix("teal") })
        else { throw CodexIssue.incompatible }
        func choose(_ prompt: RemotePrompt) -> RemoteActionRequest {
            RemoteActionRequest(
                claimantID: "simulated-phone", sessionID: prompt.sessionID, threadID: c.thread, turnID: turn,
                promptID: prompt.id, expectedRevision: prompt.revision, decision: .answers([q.id: [option.label]]))
        }
        await #expect(throws: RemoteActionError.unknownPrompt) {
            _ = try await second.respondToRemote(choose(original))
        }
        try #require(second.remoteWriteAttempts == 0 && first.remoteWriteAttempts == 0)
        print("Session audit: C reconnected, same question, fresh prompt ID, stale choice blocked")
        let incoming = try JSONDecoder().decode(RemoteActionRequest.self, from: JSONEncoder().encode(choose(replay)))
        guard case .committed = try await second.respondToRemote(incoming),
            case .duplicate = try await second.respondToRemote(incoming)
        else { throw CodexIssue.rejected }
        try await waiting(server, owner, c, turn, .ended)
        _ = try await owner.request("thread/name/set", ["threadId": c.thread, "name": Self.titleC])
        let reader = try await server.connect()
        guard try await reader.identity() == who else { throw CodexIssue.identity }
        let history = try await SessionCheck.history(reader, c.thread)
        let final = try #require(history.first)
        try SessionCheck.requireSingleUserMessage(final, client: user, text: text)
        let receipt = try second.remoteLedgerSnapshot().receipt(operationID: incoming.id)
        guard history.count == 1, final["id"] as? String == turn, receipt.deliveredAt != nil,
            receipt.state == .observed,
            second.remoteWriteAttempts == 1,
            SessionCheck.finalText(final)?.trimmingCharacters(in: .whitespacesAndNewlines) == option.label
        else { throw CodexIssue.incompatible }
        try await quota(reader, who: who, label: "after")
        print(
            "Session audit: PASS C exact selected option, duplicate suppressed, 1 write, 1 user message, original turn completed"
        )
    }

    private func verify(_ server: StoredTestServer) async throws {
        let owner = try await server.connect()
        let who = try await owner.identity()
        try await quota(owner, who: who, label: "before")
        let (a, modelA) = try await server.create(owner, identity: who, label: "A")
        let clientA = UUID()
        let nonce = "LR" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)
        let first = "LongRun 验收 A。请记住标签 \(nonce)，仅回复这个标签本身，不要使用任何工具。"
        let ta = try await SessionCheck.textTurn(
            owner, a.thread, first, client: clientA, mode: "default", model: modelA)
        try await waiting(server, owner, a, ta, .ended)
        let initial = try #require(try await SessionCheck.history(owner, a.thread).first)
        guard SessionCheck.finalText(initial)?.trimmingCharacters(in: .whitespacesAndNewlines) == nonce
        else { throw CodexIssue.incompatible }
        try SessionCheck.requireSingleUserMessage(initial, client: clientA, text: first)
        print("Session audit: A first result and client message ID matched")
        _ = try await owner.request("thread/name/set", ["threadId": a.thread, "name": Self.titleA])
        let linkA = try await server.join(a, identity: who)

        let (b, modelB) = try await server.create(owner, identity: who, label: "B")
        let clientB = UUID()
        let approval = """
            This is a command approval cancellation test. Ask for approval exactly once by calling exec_command with
            cmd "/usr/bin/printf LONGRUN_TEST_ONLY", sandbox_permissions "require_escalated" and justification
            "May I print a test marker?". The reviewer will cancel the request. Do not run any other command,
            inspect data, change files, retry, or use any other tool. If the tool is unavailable, stop.
            """
        let tb = try await SessionCheck.textTurn(
            owner, b.thread, approval, client: clientB, mode: "default", model: modelB)
        server.track(b, turn: tb)
        let clientNext = UUID()
        let followUp = "继续验收。请只回复固定前缀 OK- 加上你刚才回复的完整标签，禁止使用工具。"
        let queue = try await linkA.request("thread/queue/list", ["threadId": a.thread, "limit": 1])
        let header = try await SessionCheck.metadata(linkA, a.thread)
        guard (queue["data"] as? [JSON])?.isEmpty == true, try await linkA.identity() == who,
            (header["status"] as? JSON)?["type"] as? String == "idle",
            try await SessionCheck.history(linkA, a.thread).first?["id"] as? String == ta
        else { throw CodexIssue.ownership }
        let next = try await SessionCheck.textTurn(
            linkA, a.thread, followUp, client: clientNext, mode: "default", model: modelA)
        server.track(a, turn: next)
        try await waiting(server, owner, a, next, .ended)
        let second = try #require(try await SessionCheck.history(owner, a.thread).first)
        guard SessionCheck.finalText(second)?.trimmingCharacters(in: .whitespacesAndNewlines) == "OK-" + nonce
        else { throw CodexIssue.incompatible }
        try SessionCheck.requireSingleUserMessage(second, client: clientNext, text: followUp)
        print("Session audit: A follow-up via second link, exact OK- plus original label, one message")
        try await waiting(server, owner, b, tb, .approval)
        print("Session audit: B waitingOnApproval, A completed with matching history")
        let linkB = try await server.join(b, identity: who)
        try await SessionCheck.wait("approval replay") { linkB.remotePrompts.count == 1 }
        let p = try #require(linkB.remotePrompts.first)
        guard p.kind == .commandApproval, p.target == b, p.turnID == tb, !p.allowedDecisions.contains(.approve),
            p.allowedDecisions.contains(.cancel), linkA.remotePrompts.isEmpty
        else { throw CodexIssue.incompatible }
        let cancel = RemoteActionRequest(
            claimantID: "simulated-phone", sessionID: p.sessionID, threadID: b.thread, turnID: tb,
            promptID: p.id, expectedRevision: p.revision, decision: .cancel)
        let wire = try JSONEncoder().encode(cancel)
        let incoming = try JSONDecoder().decode(RemoteActionRequest.self, from: wire)
        guard case .committed = try await linkB.respondToRemote(incoming),
            case .duplicate = try await linkB.respondToRemote(incoming)
        else { throw CodexIssue.rejected }
        try await waiting(server, owner, b, tb, .stopped)
        let receipt = try linkB.remoteLedgerSnapshot().receipt(operationID: cancel.id)
        try #require(receipt.deliveredAt != nil && receipt.resolutionSource == .cancelled)
        print("Session audit: B interrupted, duplicate suppressed, B write attempts=\(linkB.remoteWriteAttempts)")
        _ = try await owner.request("thread/name/set", ["threadId": b.thread, "name": Self.titleB])
        let reader = try await server.connect()
        guard try await reader.identity() == who else { throw CodexIssue.identity }
        try await quota(reader, who: who, label: "after")
        for (t, title) in [(a, Self.titleA), (b, Self.titleB)] {
            try await SessionCheck.wait("persisted title") {
                guard let row = try await SessionCheck.entry(reader, t.thread, signedIn: true),
                    let recent = RecentThread(row, identity: who)
                else { return false }
                return recent.title == title && recent.target.thread == t.thread
            }
            let usage = try? await reader.request("account/usage/read", ["threadId": t.thread], timeout: 5)
            let tokens = usage.flatMap { ThreadDecoder.tokenTotal($0, for: t.thread) }
            print("Session audit: recent list verified \(title) tokens=\(tokens.map(String.init) ?? "unknown")")
        }
        let historyA = try await SessionCheck.history(reader, a.thread)
        let historyB = try await SessionCheck.history(reader, b.thread)
        guard historyA.count == 2, historyB.count == 1,
            historyA.compactMap({ $0["id"] as? String }) == [next, ta], historyB[0]["id"] as? String == tb,
            historyB[0]["status"] as? String == "interrupted", SessionCheck.finalText(historyB[0]) == nil,
            SessionCheck.finalText(historyA[1])?.trimmingCharacters(in: .whitespacesAndNewlines) == nonce,
            SessionCheck.finalText(historyA[0])?.trimmingCharacters(in: .whitespacesAndNewlines) == "OK-" + nonce
        else { throw CodexIssue.incompatible }
        try SessionCheck.requireSingleUserMessage(historyA[1], client: clientA, text: first)
        try SessionCheck.requireSingleUserMessage(historyA[0], client: clientNext, text: followUp)
        try SessionCheck.requireSingleUserMessage(historyB[0], client: clientB, text: approval)
        #expect(linkA.remoteWriteAttempts == 0 && linkB.remoteWriteAttempts == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: server.work.path).isEmpty)
        print(
            "Session audit: PASS 2 persisted threads, 3 original user messages, 2 exact final answers, 1 cancellation")
    }
}

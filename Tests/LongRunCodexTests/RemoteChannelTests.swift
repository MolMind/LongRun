import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

/// Real App Server and WebSockets. Only the provider and the two human choices are scripted.
@MainActor final class RemoteFixture {
    let service: FakeProvider
    let env: ProfileHome
    let owner: CodexConnection
    var remote: CodexConnection
    let target: Target
    let sessionID = UUID().uuidString
    var prompts = [RemotePrompt]()
    var receipts = [RemoteActionReceipt]()
    var terminals = [String: String]()

    init(_ service: FakeProvider, _ env: ProfileHome, _ owner: CodexConnection, _ remote: CodexConnection, _ id: String)
    {
        self.service = service
        self.env = env
        self.owner = owner
        self.remote = remote
        target = Target(
            environment: .isolated(env.id), host: owner.endpoint.instance.uuidString,
            account: "fixture", workspace: PrivateFiles.fingerprint(env.work.resolvingSymlinksInPath().path), thread: id
        )
        service.failFirst = false
        owner.observeEvidence = { [weak self] event in
            guard case .terminal(let thread, let turn, let status, _) = event, thread == id else { return }
            self?.terminals[turn] = status
        }
    }

    static func run(_ body: @MainActor (RemoteFixture) async throws -> Void) async throws {
        try await FakeProvider.withThread { service, env, owner, remote, id in
            guard env.test, env.store == "file", try await remote.isSignedOut(), try await owner.isSignedOut()
            else { throw CodexIssue.ownership }
            let f = RemoteFixture(service, env, owner, remote, id)
            defer { f.remote.close() }
            try await body(f)
        }
    }

    var file: URL { env.work.appending(path: "fixture-only.txt") }
    var checkpoint: URL { env.folder.appending(path: "remote-\(target.id).json") }

    func joinWaiting(_ kind: RemotePromptKind = .question, questions: Int = 1) async throws -> RemotePrompt {
        let turn = try await start(kind, questions: questions)
        try await waitForFlag(kind == .question ? "waitingOnUserInput" : "waitingOnApproval", on: target.thread)
        #expect(prompts.isEmpty && remote.remotePrompts.isEmpty)
        try await attach()
        return try await prompt(turn)
    }

    func waitForFlag(_ flag: String, on id: String) async throws {
        for _ in 0..<150 {
            let info = try await owner.request("thread/read", ["threadId": id, "includeTurns": false])
            let status = (info["thread"] as? JSON)?["status"] as? JSON
            if (status?["activeFlags"] as? [String])?.contains(flag) == true { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CodexIssue.timeout
    }

    func reconnect() async throws {
        remote.close()
        remote = try CodexConnection(env, endpoint: owner.endpoint)
        try await remote.connect()
        prompts.removeAll()
        receipts.removeAll()
        try await attach()
    }

    func claim(_ p: RemotePrompt, as person: String = "phone") throws {
        try remote.claimRemotePrompt(
            promptID: p.id, claimantID: person, sessionID: sessionID, threadID: target.thread, turnID: p.turnID,
            expectedRevision: p.revision)
    }

    func complete(_ p: RemotePrompt, _ request: RemoteActionRequest) async throws {
        try await wait("owner terminal and remote receipt") {
            self.terminals[p.turnID] != nil
                && self.receipts.contains { $0.operationID == request.id && $0.state == .observed }
        }
        #expect(terminals[p.turnID] == "completed")
        let receipt = try remote.remoteLedgerSnapshot().receipt(operationID: request.id)
        #expect(receipt.promptID == p.id && receipt.requestID == p.requestID && receipt.itemID == p.itemID)
        #expect(receipt.sessionID == p.sessionID && receipt.threadID == target.thread && receipt.turnID == p.turnID)
        #expect(receipt.committedAt != nil && receipt.deliveredAt != nil)
        #expect(receipt.resolvedAt != nil && receipt.observedAt != nil)
        #expect(receipt.state == .observed && receipt.resolutionSource == .codex)
        #expect(receipts.filter { $0.operationID == request.id && $0.state == .observed }.count == 1)
        #expect(remote.remotePrompts.isEmpty)
        #expect(!remote.remoteInvalidated)
        let history = try await owner.request(
            "thread/turns/list",
            [
                "threadId": target.thread, "limit": 1, "itemsView": "full",
            ])
        let turn = try #require((history["data"] as? [JSON])?.first)
        #expect(turn["id"] as? String == p.turnID)
        #expect((turn["items"] as? [JSON])?.filter { $0["type"] as? String == "userMessage" }.count == 1)
    }

    func output(_ p: RemotePrompt) throws -> String {
        let results = service.toolResults.filter { $0["call_id"] as? String == p.itemID }
        try #require(results.count == 1)
        return try #require(results.first?["output"] as? String)
    }

    func answers(_ p: RemotePrompt) throws -> [String: [String]] {
        let data = Data(try output(p).utf8)
        let result = try JSONSerialization.jsonObject(with: data) as? JSON
        let answers = try #require(result?["answers"] as? [String: [String: [String]]])
        return try answers.mapValues { try #require($0["answers"]) }
    }

    func attach() async throws {
        remote.observeRemotePrompt = { [weak self] in self?.prompts.append($0) }
        remote.observeRemoteReceipt = { [weak self] in self?.receipts.append($0) }
        try await remote.configureRemoteManagement(sessionID: sessionID, target: target)
    }

    func wait(_ description: String, until condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        Issue.record(
            "Timeout waiting for \(description), \(service.posts) POSTs, \(prompts.count) prompts, \(terminals.count) terminals"
        )
        throw CodexIssue.timeout
    }

    func start(_ kind: RemotePromptKind, questions: Int = 1, thread: String? = nil) async throws -> String {
        let name: String
        let arguments: JSON
        switch kind {
        case .question:
            name = "request_user_input"
            arguments = [
                "questions": (1...questions).map { i in
                    [
                        "id": "q\(i)", "header": "Step \(i)", "question": "Choose \(i)",
                        "options": ["Alpha", "Beta"].map { ["label": $0, "description": "Choose " + $0] },
                    ] as JSON
                }
            ]
        case .commandApproval:
            name = "exec_command"
            arguments = [
                "cmd": "/usr/bin/printf LONGRUN_TEST_ONLY", "sandbox_permissions": "require_escalated",
                "justification": "Print the test marker",
            ]
        case .fileApproval:
            name = "exec_command"
            arguments = [
                "cmd": """
                apply_patch <<'PATCH'
                *** Begin Patch
                *** Add File: fixture-only.txt
                +isolated marker
                *** End Patch
                PATCH
                """
            ]
        }
        let json = try JSONSerialization.data(withJSONObject: arguments)
        service.items.append([
            "type": "function_call", "name": name, "call_id": "call_" + UUID().uuidString,
            "arguments": String(decoding: json, as: UTF8.self),
        ])
        let settings: JSON = [
            "model": "longrun-local", "reasoning_effort": NSNull(), "developer_instructions": NSNull(),
        ]
        let result = try await owner.request(
            "turn/start",
            [
                "threadId": thread ?? target.thread, "clientUserMessageId": UUID().uuidString,
                "input": [["type": "text", "text": kind.rawValue, "text_elements": [String]()] as JSON],
                "collaborationMode": ["mode": kind == .fileApproval ? "default" : "plan", "settings": settings] as JSON,
            ])
        return try #require((result["turn"] as? JSON)?["id"] as? String)
    }

    func prompt(_ turn: String) async throws -> RemotePrompt {
        try await wait("original request") { prompts.contains { $0.turnID == turn } }
        return try #require(prompts.last { $0.turnID == turn })
    }

    func action(_ prompt: RemotePrompt, _ decision: RemoteDecision, id: UUID = UUID(), claimant: String = "phone")
        -> RemoteActionRequest
    {
        RemoteActionRequest(
            id: id, claimantID: claimant, sessionID: sessionID, threadID: target.thread,
            turnID: prompt.turnID, promptID: prompt.id, expectedRevision: prompt.revision, decision: decision)
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
@MainActor struct RemoteChannelTests {
    @Test func multiQuestionAndBothSingleUseApprovalsCompleteTheOriginalTurns() async throws {
        try await RemoteFixture.run { f in
            let p = try await f.joinWaiting(questions: 2)
            #expect(p.target == f.target && p.kind == .question)
            #expect(p.questions.map(\.id) == ["q1", "q2"])
            #expect(p.questions.first?.options.map(\.label) == ["Alpha", "Beta"])
            try f.claim(p)
            #expect(throws: RemoteActionError.claimedByOther) { try f.claim(p, as: "tablet") }
            for invalid in [
                RemoteDecision.approve, .answers(["q1": ["Alpha"]]),
                .answers(["q1": ["Beta"], "wrong": ["Alpha"]]), .answers(["q1": [""], "q2": []]),
            ] {
                await #expect(throws: RemoteActionError.invalidDecision) {
                    _ = try await f.remote.respondToRemote(f.action(p, invalid))
                }
            }
            #expect(f.remote.remoteWriteAttempts == 0 && f.service.posts == 1)
            let choices = ["q1": ["Alpha"], "q2": ["Beta"]]
            let action = f.action(p, .answers(choices))
            let incoming = try JSONDecoder().decode(RemoteActionRequest.self, from: JSONEncoder().encode(action))
            guard case .committed = try await f.remote.respondToRemote(incoming) else {
                Issue.record("No commit for validated response")
                return
            }
            try await f.complete(p, action)
            #expect(try f.answers(p) == choices)

            let command = try await f.prompt(f.start(.commandApproval))
            try #require(command.kind == .commandApproval && command.body.contains("/usr/bin/printf LONGRUN_TEST_ONLY"))
            try #require(command.allowedDecisions.contains(.approve))
            let allowCommand = f.action(command, .approve)
            _ = try await f.remote.respondToRemote(allowCommand)
            try await f.complete(command, allowCommand)
            let output = try f.output(command)
            #expect(output.contains("exited with code 0") && output.hasSuffix("LONGRUN_TEST_ONLY"))

            let patch = try await f.prompt(f.start(.fileApproval))
            try #require(
                patch.kind == .fileApproval && patch.body.contains("fixture-only.txt")
                    && patch.body.contains("isolated marker"))
            try #require(patch.allowedDecisions.contains(.approve))
            #expect(!FileManager.default.fileExists(atPath: f.file.path))
            let allowFile = f.action(patch, .approve)
            _ = try await f.remote.respondToRemote(allowFile)
            try await f.complete(patch, allowFile)
            #expect(try f.output(patch).contains("fixture-only.txt"))
            #expect(try String(contentsOf: f.file, encoding: .utf8) == "isolated marker\n")
            #expect(try FileManager.default.contentsOfDirectory(atPath: f.env.work.path) == ["fixture-only.txt"])
            #expect(f.remote.remoteWriteAttempts == 3 && f.service.posts == 6)
            let data = try String(contentsOf: f.checkpoint, encoding: .utf8)
            for text in [
                "Alpha", "Beta", "Choose", "fixture-only.txt", "isolated marker", "LONGRUN_TEST_ONLY", "phone",
            ] {
                #expect(!data.contains(text))
            }
        }
    }

    @Test func rejectFileAndCancelCommandKeepWorkspaceEmpty() async throws {
        try await RemoteFixture.run { f in
            let file = try await f.joinWaiting(.fileApproval)
            let reject = f.action(file, .reject)
            _ = try await f.remote.respondToRemote(reject)
            try await f.complete(file, reject)
            #expect(try f.output(file).contains("rejected by user"))
            #expect(!FileManager.default.fileExists(atPath: f.file.path))
            let p = try await f.prompt(f.start(.commandApproval))
            try #require(p.allowedDecisions.contains(.cancel))
            if !p.allowedDecisions.contains(.reject) {
                await #expect(throws: RemoteActionError.invalidDecision) {
                    _ = try await f.remote.respondToRemote(f.action(p, .reject))
                }
                #expect(f.remote.remoteWriteAttempts == 1)
            }
            let cancel = f.action(p, .cancel)
            _ = try await f.remote.respondToRemote(cancel)
            try await f.wait("interruption") {
                f.terminals[p.turnID] != nil
                    && f.receipts.contains { $0.operationID == cancel.id && $0.state == .resolved }
            }
            #expect(f.terminals[p.turnID] == "interrupted")
            let result = try f.remote.remoteLedgerSnapshot().receipt(operationID: cancel.id)
            #expect(result.state == .resolved && result.resolutionSource == .cancelled && result.observedAt == nil)
            #expect(f.remote.remoteWriteAttempts == 2)
            #expect(!f.service.toolResults.contains { $0["call_id"] as? String == p.itemID })
            #expect(try FileManager.default.contentsOfDirectory(atPath: f.env.work.path).isEmpty)
        }
    }
}

extension RemoteChannelTests {
    @Test func concurrentClicksAndNewOperationsOnlyWriteOnce() async throws {
        try await RemoteFixture.run { f in
            let first = try await f.joinWaiting()
            try f.claim(first)
            let request = f.action(first, .answers(["q1": ["Beta"]]))
            f.service.hold = 2
            defer { f.service.hold = nil }
            let clicks = (0..<10).map { _ in
                Task { @MainActor in try await f.remote.respondToRemote(request) }
            }
            var committed = 0
            var duplicates = 0
            for task in clicks {
                switch try await task.value {
                case .committed: committed += 1
                case .duplicate: duplicates += 1
                case .alreadyResolved: Issue.record("The same operation lost its identity")
                }
            }
            #expect(committed == 1 && duplicates == 9)
            try await f.wait("tool response") { f.service.posts == 2 }
            try await f.wait("resolution") { f.receipts.contains { $0.resolvedAt != nil } }
            let early = try f.remote.remoteLedgerSnapshot().receipt(operationID: request.id)
            #expect(early.state == .delivered && early.observedAt == nil)
            let different = f.action(first, .answers(["q1": ["Alpha"]]))
            guard case .alreadyResolved(let seen) = try await f.remote.respondToRemote(different) else {
                Issue.record("A second operation acquired the request")
                return
            }
            #expect(seen.operationID == request.id)
            await #expect(throws: RemoteActionError.unknownOperation) {
                _ = try await f.remote.respondToRemote(f.action(first, different.decision, id: request.id))
            }
            f.service.hold = nil
            try await f.complete(first, request)
            #expect(try f.answers(first) == ["q1": ["Beta"]])
            #expect(f.remote.remoteWriteAttempts == 1 && f.service.posts == 2)

            // A late action during the next user-input wait must only read the old receipt.
            let next = try await f.prompt(f.start(.question))
            try #require(next.requestID != first.requestID)
            guard case .duplicate(let old) = try await f.remote.respondToRemote(request) else {
                Issue.record("A repeat action was not deduplicated")
                return
            }
            #expect(old.state == .observed && old.turnID == first.turnID)
            #expect(f.remote.remotePrompts.map(\.id) == [next.id])
            let competing = ["Alpha", "Beta"].map { choice in
                let action = f.action(next, .answers(["q1": [choice]]))
                return Task { @MainActor in (action, try await f.remote.respondToRemote(action)) }
            }
            var winners = [RemoteActionRequest]()
            for task in competing {
                let (action, result) = try await task.value
                switch result {
                case .committed: winners.append(action)
                case .alreadyResolved: break
                case .duplicate: Issue.record("Two distinct operations were treated as one")
                }
            }
            try #require(winners.count == 1)
            try await f.complete(next, winners[0])
            #expect(try RemoteDecision.answers(f.answers(next)) == winners[0].decision)
            #expect(f.remote.remoteWriteAttempts == 2 && f.service.posts == 4)
        }
    }

    @Test func pendingQuestionRequiresFreshReplayAndClaimAfterReconnect() async throws {
        try await RemoteFixture.run { f in
            let first = try await f.joinWaiting()
            try f.claim(first)
            let old = f.action(first, .answers(["q1": ["Alpha"]]))
            let closed = f.remote
            try await f.reconnect()
            let fresh = try await f.prompt(first.turnID)
            #expect(fresh.requestID == first.requestID && fresh.itemID == first.itemID)
            #expect(fresh.id != first.id && fresh.revision != first.revision && fresh.claimantID == nil)
            #expect(closed.remotePrompts.isEmpty && f.prompts.count == 1)
            await #expect(throws: CodexIssue.ownership) { _ = try await closed.respondToRemote(old) }
            await #expect(throws: RemoteActionError.unknownPrompt) { _ = try await f.remote.respondToRemote(old) }
            #expect(throws: RemoteActionError.staleRevision) {
                try f.remote.claimRemotePrompt(
                    promptID: fresh.id, claimantID: "phone", sessionID: fresh.sessionID,
                    threadID: f.target.thread, turnID: fresh.turnID, expectedRevision: first.revision)
            }
            #expect(f.remote.remoteWriteAttempts == 0 && f.service.posts == 1)
            try f.claim(fresh, as: "tablet")
            let answer = f.action(fresh, .answers(["q1": ["Beta"]]), claimant: "tablet")
            _ = try await f.remote.respondToRemote(answer)
            try await f.complete(fresh, answer)
            #expect(try f.answers(fresh) == ["q1": ["Beta"]])
            #expect(f.remote.remoteWriteAttempts == 1 && f.service.posts == 2)
        }
    }

    @Test func disconnectedAfterSendReconcilesOriginalTurnWithoutResending() async throws {
        try await RemoteFixture.run { f in
            let prompt = try await f.joinWaiting()
            let answer = f.action(prompt, .answers(["q1": ["Beta"]]))
            f.service.hold = 2
            defer { f.service.hold = nil }
            _ = try await f.remote.respondToRemote(answer)
            try await f.wait("delivered response") { f.service.posts == 2 }
            let before = try f.remote.remoteLedgerSnapshot().receipt(operationID: answer.id)
            #expect(before.state == .delivered && before.observedAt == nil)
            #expect(f.remote.remoteWriteAttempts == 1)
            f.remote.close()
            f.service.hold = nil
            try await f.wait("original turn finished offline") { f.terminals[prompt.turnID] == "completed" }
            try await f.reconnect()
            let restored = try f.remote.remoteLedgerSnapshot().receipt(operationID: answer.id)
            #expect(restored.state == .observed && restored.observedAt != nil && restored.decision == nil)
            #expect(restored.promptID == before.promptID && restored.requestID == before.requestID)
            #expect(f.remote.remotePrompts.isEmpty && f.prompts.isEmpty)
            guard case .duplicate(let replay) = try await f.remote.respondToRemote(answer) else {
                Issue.record("Missing recovered operation")
                return
            }
            #expect(replay == restored)
            guard case .alreadyResolved = try await f.remote.respondToRemote(f.action(prompt, answer.decision)) else {
                Issue.record("New action replaced the recovered operation")
                return
            }
            #expect(f.remote.remoteWriteAttempts == 0 && f.service.posts == 2)
            #expect(try f.answers(prompt) == ["q1": ["Beta"]])
        }
    }
}

extension RemoteChannelTests {
    @Test func lostConnectionAtCommitDoesNotResendUncertainApproval() async throws {
        try await RemoteFixture.run { f in
            let command = try await f.joinWaiting(.commandApproval)
            let approve = f.action(command, .approve)
            // Disconnect exactly between durable commit and the socket write.
            let channel = f.remote
            channel.observeRemoteReceipt = { [weak channel] receipt in
                if receipt.state == .committed { channel?.close() }
            }
            await #expect(throws: CodexIssue.disconnected) { _ = try await channel.respondToRemote(approve) }
            let saved = try #require(try PrivateFiles.read(RemotePromptLedger.self, from: f.checkpoint))
            let first = try saved.receipt(operationID: approve.id)
            #expect(first.state == .committed && first.deliveredAt == nil && first.observedAt == nil)
            #expect(channel.remoteWriteAttempts == 0)
            try await f.reconnect()
            try await f.waitForFlag("waitingOnApproval", on: f.target.thread)
            #expect(f.remote.remotePrompts.isEmpty && f.prompts.isEmpty)
            guard case .duplicate(let replay) = try await f.remote.respondToRemote(approve) else {
                Issue.record("Uncertain approval was eligible for retry")
                return
            }
            #expect(replay == first)
            guard case .alreadyResolved = try await f.remote.respondToRemote(f.action(command, .approve)) else {
                Issue.record("A new action bypassed the uncertain commit")
                return
            }
            #expect(f.remote.remoteWriteAttempts == 0 && f.service.posts == 1 && f.service.toolResults.isEmpty)
            _ = try await f.owner.request("turn/interrupt", ["threadId": f.target.thread, "turnId": command.turnID])
            try await f.wait("owner cancellation") {
                f.receipts.contains { $0.operationID == approve.id && $0.state == .resolved }
            }
            let after = try f.remote.remoteLedgerSnapshot().receipt(operationID: approve.id)
            #expect(after.resolutionSource == .cancelled && after.deliveredAt == nil && after.observedAt == nil)
        }
    }

    @Test func checkpointFailurePreventsAnyWrite() async throws {
        try await RemoteFixture.run { f in
            let p = try await f.joinWaiting(.commandApproval)
            let action = f.action(p, .approve)
            // The test owns this fresh profile. A directory cannot be replaced by the checkpoint file.
            try PrivateFiles.directory(f.checkpoint)
            await #expect(throws: StorageError.self) { _ = try await f.remote.respondToRemote(action) }
            #expect(f.remote.remotePrompts.isEmpty)
            #expect(throws: RemoteActionError.unknownOperation) {
                try f.remote.remoteLedgerSnapshot().receipt(operationID: action.id)
            }
            await #expect(throws: CodexIssue.ownership) { _ = try await f.remote.respondToRemote(action) }
            try await f.waitForFlag("waitingOnApproval", on: f.target.thread)
            #expect(f.remote.remoteWriteAttempts == 0 && f.service.posts == 1)
            _ = try await f.owner.request("turn/interrupt", ["threadId": f.target.thread, "turnId": p.turnID])
            try await f.wait("interrupted") { f.terminals[p.turnID] == "interrupted" }
        }
    }

    @Test func aManualAnswerAfterAnUnsentCommitNeverBecomesARemoteDelivery() async throws {
        try await RemoteFixture.run { f in
            let p = try await f.joinWaiting()
            let action = f.action(p, .answers(["q1": ["Beta"]]))
            let prior = f.remote
            prior.observeRemoteReceipt = { [weak prior] receipt in
                if receipt.state == .committed { prior?.close() }
            }
            await #expect(throws: CodexIssue.disconnected) { _ = try await prior.respondToRemote(action) }
            #expect(prior.remoteWriteAttempts == 0)
            try await f.withNativePeer(p) { respond in
                try await respond()
                try await f.wait("manual completion after local commit") { f.terminals[p.turnID] == "completed" }
            }
            try await f.reconnect()
            guard case .duplicate(let receipt) = try await f.remote.respondToRemote(action) else {
                Issue.record("The old commit became eligible for another write")
                return
            }
            #expect(receipt.state == .committed && receipt.deliveredAt == nil && receipt.observedAt != nil)
            #expect(f.remote.remoteWriteAttempts == 0 && f.service.posts == 2 && f.remote.remotePrompts.isEmpty)
            #expect(try f.answers(p) == ["q1": ["Alpha"]])
        }
    }
}

/// An independent native peer has no access to LongRun's journal. It uses its own
/// App Server request, exactly as a desktop client outside LongRun's lock would.
extension RemoteFixture {
    func withNativePeer(
        _ prompt: RemotePrompt, _ run: @MainActor (_ respond: @MainActor () async throws -> Void) async throws -> Void
    ) async throws {
        guard env.test, env.store == "file", prompt.target == target, try await owner.isSignedOut(),
            try Endpoint.current(env) == owner.endpoint
        else { throw CodexIssue.ownership }
        let relay = try Relay(endpoint: owner.endpoint)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config)
        let socket = session.webSocketTask(with: try await relay.start())
        socket.maximumMessageSize = 16 * 1024 * 1024
        socket.resume()
        let timeout = Task {
            try await Task.sleep(for: .seconds(12))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer {
            timeout.cancel()
            socket.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
            relay.stop()
        }
        func send(_ object: JSON) async throws {
            let data = try JSONSerialization.data(withJSONObject: object)
            try await socket.send(.string(String(decoding: data, as: UTF8.self)))
        }
        func read() async throws -> JSON {
            let data: Data
            switch try await socket.receive() {
            case .data(let bytes): data = bytes
            case .string(let text): data = Data(text.utf8)
            @unknown default: throw CodexIssue.incompatible
            }
            guard let frame = try JSONSerialization.jsonObject(with: data) as? JSON, frame["error"] == nil
            else { throw CodexIssue.rejected }
            return frame
        }
        try await send([
            "id": 7001, "method": "initialize",
            "params": [
                "clientInfo": ["name": "native-fixture", "version": "dev"], "capabilities": ["experimentalApi": true],
            ] as JSON,
        ])
        let initFrame = try await read()
        guard let home = (initFrame["result"] as? JSON)?["codexHome"] as? String,
            URL(fileURLWithPath: home).resolvingSymlinksInPath().path == env.home.resolvingSymlinksInPath().path
        else { throw CodexIssue.ownership }
        try await send(["method": "initialized"])
        try await send([
            "id": 7002, "method": "thread/resume",
            "params": ["threadId": target.thread, "excludeTurns": true] as JSON,
        ])
        var requestID: Any?
        var joined = false
        while requestID == nil || !joined {
            let frame = try await read()
            if frame["id"] as? Int == 7002, let result = frame["result"] as? JSON {
                guard (result["thread"] as? JSON)?["id"] as? String == target.thread else { throw CodexIssue.ownership }
                joined = true
            }
            if let method = frame["method"] as? String, frame["id"] != nil {
                let expected =
                    prompt.kind == .question ? "item/tool/requestUserInput" : "item/fileChange/requestApproval"
                guard method == expected, let p = frame["params"] as? JSON, p["threadId"] as? String == target.thread,
                    p["turnId"] as? String == prompt.turnID, p["itemId"] as? String == prompt.itemID,
                    RemoteWire.identifier(frame["id"]) == prompt.requestID
                else { throw CodexIssue.ownership }
                requestID = frame["id"]
            }
        }
        let id = try #require(requestID)
        let result: JSON =
            prompt.kind == .question
            ? ["answers": ["q1": ["answers": ["Alpha"]]]] : ["decision": "decline"]
        try await run {
            try await send(["id": id, "result": result])
        }
    }
}

extension RemoteChannelTests {
    @Test func nativeAnswerAndRejectionRetireTheRemoteClaim() async throws {
        try await RemoteFixture.run { f in
            let question = try await f.joinWaiting()
            for kind in [RemotePromptKind.question, .fileApproval] {
                let p = kind == .question ? question : try await f.prompt(f.start(.fileApproval))
                try f.claim(p)
                let late = f.action(p, kind == .question ? .answers(["q1": ["Beta"]]) : .approve)
                try await f.withNativePeer(p) { respond in
                    try await respond()
                    try await f.wait("other client resolution") {
                        f.receipts.contains { $0.promptID == p.id && $0.state == .resolved }
                            && f.terminals[p.turnID] != nil
                    }
                }
                guard case .alreadyResolved(let receipt) = try await f.remote.respondToRemote(late) else {
                    Issue.record("A desktop decision did not invalidate the remote claim")
                    return
                }
                #expect(receipt.resolutionSource == .codex && receipt.operationID == nil && receipt.decision == nil)
                #expect(receipt.resolvedAt != nil && receipt.deliveredAt == nil && receipt.observedAt == nil)
                #expect(f.remote.remoteWriteAttempts == 0 && f.remote.remotePrompts.isEmpty)
                #expect(f.receipts.filter { $0.promptID == p.id }.count == 1)
                if kind == .question {
                    #expect(try f.answers(p) == ["q1": ["Alpha"]])
                } else {
                    #expect(try f.output(p).contains("rejected by user"))
                    #expect(!FileManager.default.fileExists(atPath: f.file.path))
                }
            }
            #expect(f.service.posts == 4)
        }
    }
}

extension RemoteChannelTests {
    @Test func onlyTheAuthorizedThreadCanBeAnsweredEvenWhenSubscribedToTwo() async throws {
        try await RemoteFixture.run { f in
            let first = try await f.joinWaiting()
            let result = try await f.owner.request(
                "thread/start",
                [
                    "cwd": f.env.work.path, "sandbox": "read-only", "approvalPolicy": "on-request",
                    "threadSource": "fixture", "modelProvider": "fixture", "model": "longrun-local",
                ])
            let other = try #require((result["thread"] as? JSON)?["id"] as? String)
            try #require(other != first.target.thread && result["modelProvider"] as? String == "fixture")
            let second = try await f.start(.question, thread: other)
            try await f.waitForFlag("waitingOnUserInput", on: other)
            // This subscription is deliberately made by the test, outside the channel's authorized join.
            _ = try await f.remote.request("thread/resume", ["threadId": other, "excludeTurns": true])
            #expect(f.remote.remotePrompts.map(\.id) == [first.id])
            let wrong = RemoteActionRequest(
                claimantID: "phone", sessionID: f.sessionID, threadID: other, turnID: second,
                promptID: first.id, expectedRevision: first.revision, decision: .answers(["q1": ["Alpha"]]))
            await #expect(throws: RemoteActionError.wrongScope) { _ = try await f.remote.respondToRemote(wrong) }
            let answer = f.action(first, .answers(["q1": ["Beta"]]))
            _ = try await f.remote.respondToRemote(answer)
            try await f.complete(first, answer)
            try await f.waitForFlag("waitingOnUserInput", on: other)
            #expect(try f.answers(first) == ["q1": ["Beta"]])
            #expect(f.remote.remoteWriteAttempts == 1 && f.service.posts == 3)
            #expect(f.prompts.count == 1 && f.receipts.allSatisfy { $0.threadID == f.target.thread })
            _ = try await f.owner.request("turn/interrupt", ["turnId": second, "threadId": other])
        }
    }

    @Test func wrongOwnerAndCompetingHostCannotAcquireTheSameThread() async throws {
        try await RemoteFixture.run { f in
            let t = f.target
            for wrong in [
                Target(environment: .daily, host: t.host, account: t.account, workspace: t.workspace, thread: t.thread),
                Target(
                    environment: .isolated(UUID()), host: t.host, account: t.account, workspace: t.workspace,
                    thread: t.thread),
                Target(
                    environment: t.environment, host: UUID().uuidString, account: t.account, workspace: t.workspace,
                    thread: t.thread),
                Target(
                    environment: t.environment, host: t.host, account: "wrong", workspace: t.workspace, thread: t.thread
                ),
                Target(
                    environment: t.environment, host: t.host, account: t.account, workspace: "wrong", thread: t.thread),
            ] {
                await #expect(throws: CodexIssue.ownership) {
                    try await f.remote.configureRemoteManagement(sessionID: f.sessionID, target: wrong)
                }
            }
            let p = try await f.joinWaiting(.commandApproval)
            await #expect(throws: StorageError.self) {
                try await f.owner.configureRemoteManagement(sessionID: f.sessionID, target: t)
            }
            await #expect(throws: CodexIssue.ownership) {
                try await f.remote.configureRemoteManagement(sessionID: UUID().uuidString, target: t)
            }
            #expect(f.owner.remotePrompts.isEmpty && f.remote.remotePrompts.count == 1)
            try #require(p.body.contains("/usr/bin/printf LONGRUN_TEST_ONLY"))
            let action = f.action(p, .approve)
            let clicks = (0..<6).map { _ in Task { @MainActor in try await f.remote.respondToRemote(action) } }
            var commits = 0
            for click in clicks {
                if case .committed = try await click.value { commits += 1 }
            }
            try await f.complete(p, action)
            #expect(commits == 1 && f.remote.remoteWriteAttempts == 1 && f.owner.remoteWriteAttempts == 0)
            #expect(try f.output(p).hasSuffix("LONGRUN_TEST_ONLY"))
            #expect(f.service.posts == 2)
        }
    }

    @Test func aReplayedFileApprovalNeedsNewAuthorityAndItsOwnPreview() async throws {
        try await RemoteFixture.run { f in
            let p = try await f.joinWaiting(.fileApproval)
            try f.claim(p)
            try await f.reconnect()
            let replay = try await f.prompt(p.turnID)
            #expect(replay.requestID == p.requestID && replay.id != p.id && replay.revision != p.revision)
            await #expect(throws: RemoteActionError.unknownPrompt) {
                _ = try await f.remote.respondToRemote(f.action(p, .approve))
            }
            #expect(f.remote.remoteWriteAttempts == 0)
            let hasPatch = replay.body.contains("fixture-only.txt") && replay.body.contains("isolated marker")
            try #require(replay.allowedDecisions.contains(.approve) == hasPatch)
            let action = f.action(replay, hasPatch ? .approve : .reject)
            _ = try await f.remote.respondToRemote(action)
            try await f.complete(replay, action)
            #expect(FileManager.default.fileExists(atPath: f.file.path) == hasPatch)
            #expect(f.remote.remoteWriteAttempts == 1)
        }
    }
}

extension RemoteChannelTests {
    @Test func nativeAnswerDuringDisconnectDoesNotReopenTheQuestion() async throws {
        try await RemoteFixture.run { f in
            let p = try await f.joinWaiting()
            try f.claim(p)
            let late = f.action(p, .answers(["q1": ["Beta"]]))
            f.remote.close()
            try await f.withNativePeer(p) { respond in
                try await respond()
                try await f.wait("answer while disconnected") { f.terminals[p.turnID] == "completed" }
            }
            try await f.reconnect()
            #expect(f.prompts.isEmpty && f.remote.remotePrompts.isEmpty)
            await #expect(throws: RemoteActionError.unknownPrompt) { _ = try await f.remote.respondToRemote(late) }
            #expect(f.remote.remoteWriteAttempts == 0 && f.service.posts == 2)
            #expect(try f.answers(p) == ["q1": ["Alpha"]])
            let next = try await f.prompt(f.start(.question))
            await #expect(throws: RemoteActionError.unknownPrompt) { _ = try await f.remote.respondToRemote(late) }
            #expect(f.remote.remotePrompts.map(\.id) == [next.id])
            let fresh = f.action(next, .answers(["q1": ["Beta"]]))
            _ = try await f.remote.respondToRemote(fresh)
            try await f.complete(next, fresh)
            #expect(try f.answers(next) == ["q1": ["Beta"]])
            #expect(f.remote.remoteWriteAttempts == 1 && f.service.posts == 4)
        }
    }

    @Test func unsubscribeRevokesLocalWritesAndLeavesQuestionWithOwner() async throws {
        try await RemoteFixture.run { f in
            let p = try await f.joinWaiting()
            try f.claim(p)
            let answer = f.action(p, .answers(["q1": ["Beta"]]))
            let result = try await f.remote.request("thread/unsubscribe", ["threadId": f.target.thread])
            #expect(result["status"] as? String == "unsubscribed")
            #expect(f.remote.remotePrompts.isEmpty && f.remote.remoteInvalidated)
            await #expect(throws: CodexIssue.ownership) { _ = try await f.remote.respondToRemote(answer) }
            try await f.waitForFlag("waitingOnUserInput", on: f.target.thread)
            try await f.withNativePeer(p) { respond in
                try await respond()
                try await f.wait("owner after unsubscribe") { f.terminals[p.turnID] == "completed" }
            }
            #expect(try f.answers(p) == ["q1": ["Alpha"]])
            #expect(f.remote.remoteWriteAttempts == 0 && f.receipts.isEmpty)
        }
    }

    @Test func competingDesktopAndRemoteAnswerProduceExactlyOneToolResult() async throws {
        try await RemoteFixture.run { f in
            let first = try await f.joinWaiting()
            for index in 0..<6 {
                let p = index == 0 ? first : try await f.prompt(f.start(.question))
                let answer = f.action(p, .answers(["q1": ["Beta"]]))
                let before = f.remote.remoteWriteAttempts
                try await f.withNativePeer(p) { respond in
                    let action = Task { @MainActor in try await f.remote.respondToRemote(answer) }
                    if index.isMultiple(of: 2) { await Task.yield() }
                    try await respond()
                    let result = try await action.value
                    try await f.wait("winner of simultaneous responses") {
                        f.terminals[p.turnID] == "completed"
                            && f.receipts.contains {
                                $0.promptID == p.id && ($0.state == .resolved || $0.state == .observed)
                            }
                    }
                    let choices = try f.answers(p)
                    #expect(choices == ["q1": ["Alpha"]] || choices == ["q1": ["Beta"]])
                    switch result {
                    case .alreadyResolved(let receipt):
                        #expect(receipt.operationID == nil && choices == ["q1": ["Alpha"]])
                        #expect(f.remote.remoteWriteAttempts == before)
                    case .committed:
                        #expect(f.remote.remoteWriteAttempts == before + 1)
                    case .duplicate:
                        Issue.record("Unexpected duplicate for the first remote attempt")
                    }
                }
                #expect(f.service.posts == 2 * (index + 1))
                #expect(
                    f.receipts.filter { $0.promptID == p.id && ($0.state == .resolved || $0.state == .observed) }.count
                        == 1)
            }
        }
    }
}

extension RemoteChannelTests {
    @Test func offlineRecoveryUsesTheOriginalTurnPastTheFirstPage() async throws {
        try await RemoteFixture.run { f in
            let p = try await f.joinWaiting()
            let request = f.action(p, .answers(["q1": ["Beta"]]))
            f.service.hold = 2
            defer { f.service.hold = nil }
            _ = try await f.remote.respondToRemote(request)
            try await f.wait("original tool response") { f.service.posts == 2 }
            f.remote.close()
            f.service.hold = nil
            try await f.wait("first terminal") { f.terminals[p.turnID] == "completed" }
            // Move the original receipt beyond the default page without reading any real history.
            for i in 1...50 {
                let response = try await f.owner.request(
                    "turn/start",
                    [
                        "threadId": f.target.thread, "clientUserMessageId": UUID().uuidString,
                        "input": [["type": "text", "text": "local page \(i)", "text_elements": [String]()] as JSON],
                    ])
                let turn = try #require((response["turn"] as? JSON)?["id"] as? String)
                try await f.wait("local page turn") { f.terminals[turn] == "completed" }
            }
            let newest = try await f.owner.request(
                "thread/turns/list", ["threadId": f.target.thread, "limit": 50, "itemsView": "notLoaded"])
            let page = try #require(newest["data"] as? [JSON])
            try #require(newest["nextCursor"] is String && !page.contains { $0["id"] as? String == p.turnID })
            try await f.reconnect()
            let saved = try f.remote.remoteLedgerSnapshot().receipt(operationID: request.id)
            #expect(saved.turnID == p.turnID && saved.state == .observed && saved.observedAt != nil)
            #expect(f.remote.remoteWriteAttempts == 0 && f.service.posts == 52)
        }
    }
}

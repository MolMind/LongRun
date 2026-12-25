import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

/// Validation-only operations. These helpers are never linked into the app.
@MainActor enum SessionCheck {
    static func history(_ link: CodexChannel, _ id: String) async throws -> [JSON] {
        let page = try await link.request(
            "thread/turns/list",
            [
                "threadId": id, "limit": 10, "itemsView": "full", "deferImages": true, "sortDirection": "desc",
            ])
        return try #require(page["data"] as? [JSON])
    }

    static func entry(
        _ link: CodexChannel, _ id: String, archived: Bool = false,
        signedIn: Bool = false
    ) async throws -> JSON? {
        let page = try await link.request(
            "thread/list",
            [
                "includedThreadIds": [id], "archived": archived, "limit": 2, "useStateDbOnly": true,
                "sourceKinds": ["appServer", "vscode", "cli"], "currentAccountOnly": signedIn,
            ])
        let rows = try #require(page["data"] as? [JSON])
        guard rows.count <= 1, rows.allSatisfy({ $0["id"] as? String == id }) else { throw CodexIssue.ownership }
        return rows.first
    }

    static func metadata(_ link: CodexChannel, _ id: String) async throws -> JSON {
        let response = try await link.request("thread/read", ["threadId": id, "includeTurns": false])
        let row = try #require(response["thread"] as? JSON)
        guard row["id"] as? String == id, row["ephemeral"] as? Bool == false else { throw CodexIssue.ownership }
        return row
    }

    static func wait(
        _ label: String, seconds: Int = 10,
        until condition: @MainActor () async throws -> Bool
    ) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < end {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("Timed out waiting for \(label)")
        throw CodexIssue.timeout
    }

    static func textTurn(
        _ link: CodexChannel, _ id: String, _ text: String, client: UUID = UUID(),
        mode: String? = nil, model: String? = nil
    ) async throws -> String {
        var args: JSON = [
            "threadId": id, "clientUserMessageId": client.uuidString,
            "input": [["type": "text", "text": text, "text_elements": [String]()] as JSON],
        ]
        if let mode, let model {
            let settings: JSON = ["model": model, "reasoning_effort": "low", "developer_instructions": NSNull()]
            args["collaborationMode"] = ["mode": mode, "settings": settings] as JSON
        }
        let result = try await link.request("turn/start", args, timeout: 40)
        return try #require((result["turn"] as? JSON)?["id"] as? String)
    }

    /// Some Codex versions mark the choice itself as a final answer.
    static func finalText(_ turn: JSON) -> String? {
        guard turn["status"] as? String == "completed", let items = turn["items"] as? [JSON],
            let item = items.last(where: { $0["type"] as? String == "agentMessage" }),
            item["phase"] as? String == "final_answer", item["delivery"] as? String != "async",
            item["questions"] == nil || item["questions"] is NSNull || (item["questions"] as? [JSON])?.isEmpty == true,
            let text = item["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return text
    }

    /// Narrow test contract. An async question is a message, not a JSON-RPC request.
    static func choices(_ turn: JSON) -> [String]? {
        guard turn["status"] as? String == "completed", let items = turn["items"] as? [JSON],
            let item = items.last(where: { $0["type"] as? String == "agentMessage" }),
            item["delivery"] as? String == "async", let questions = item["questions"] as? [JSON],
            questions.count == 1, let options = questions[0]["options"] as? [String], options.count == 2,
            Set(options).count == 2, options.allSatisfy({ !$0.isEmpty })
        else { return nil }
        return options
    }

    static func requireSingleUserMessage(_ turn: JSON, client: UUID, text: String) throws {
        let entries = (turn["items"] as? [JSON] ?? []).filter { $0["type"] as? String == "userMessage" }
        try #require(entries.count == 1 && ThreadDecoder.receipt(turn, matching: client) == client)
        let content = try #require(entries.first?["content"] as? [JSON])
        guard content.count == 1, content.first?["text"] as? String == text else { throw CodexIssue.incompatible }
    }
}

@MainActor struct SessionResultTests {
    @Test func onlyACompletedNonQuestionIsAResult() {
        let answer: JSON = ["type": "agentMessage", "phase": "final_answer", "text": "done"]
        var question = answer
        question["questions"] = [["title": "Choose", "options": ["Alpha", "Beta"]] as JSON]
        question["delivery"] = "async"
        func turn(_ status: String, _ items: [JSON]) -> JSON { ["status": status, "items": items] }
        for status in ["inProgress", "failed", "interrupted"] {
            #expect(SessionCheck.finalText(turn(status, [answer])) == nil)
            #expect(SessionCheck.choices(turn(status, [question])) == nil)
        }
        let asked = turn("completed", [answer, question])
        #expect(SessionCheck.finalText(asked) == nil)
        #expect(SessionCheck.choices(asked) == ["Alpha", "Beta"])
        #expect(SessionCheck.finalText(turn("completed", [question, answer])) == "done")
        for phase in ["commentary", "final_answer"] {
            let text = phase == "commentary" ? "working" : " \n"
            #expect(
                SessionCheck.finalText(turn("completed", [["type": "agentMessage", "phase": phase, "text": text]]))
                    == nil)
        }
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
@MainActor struct SessionManagementTests {
    private func freshThread(_ f: RemoteFixture) async throws -> String {
        let result = try await f.owner.request(
            "thread/start",
            [
                "cwd": f.env.work.path, "sandbox": "read-only", "approvalPolicy": "on-request",
                "threadSource": "fixture", "modelProvider": "fixture", "model": "longrun-local", "ephemeral": false,
            ])
        let row = try #require(result["thread"] as? JSON)
        let id = try #require(row["id"] as? String)
        guard UUID(uuidString: id) != nil, id != f.target.thread, row["modelProvider"] as? String == "fixture",
            row["ephemeral"] as? Bool == false, (row["turns"] as? [JSON])?.isEmpty == true
        else { throw CodexIssue.ownership }
        return id
    }

    @Test func poolBindingKeepsOneCodexGuardWhileThreadsStayIndependent() async throws {
        try await RemoteFixture.run { f in
            let a = try await f.joinWaiting()
            let id = try await freshThread(f)
            let other = Target(
                environment: f.target.environment, host: f.target.host, account: f.target.account,
                workspace: f.target.workspace, thread: id)
            let url = f.env.folder.appending(path: "bind-check.json")
            var book = Book()
            let pool = try book.create(name: "test pool")
            do {
                let journal = try WatchJournal(url: url)
                try journal.update { try $0.bind(f.target, to: pool.id, at: Date()) }
                #expect(throws: PoolIssue.apiGuardConflict) {
                    try journal.update { try $0.bind(other, to: pool.id, at: Date()) }
                }
                #expect(journal.state.records.count == 1 && journal.state.guards.count == 1)
                print("Pool check: second Codex guard rejected while one environment remains bound")
                try journal.update { try $0.attach(other, to: pool.id, at: Date()) }
                #expect(journal.state.records.count == 2)
            }
            let restored = try WatchJournal(url: url)
            #expect(restored.state.records.count == 2 && restored.state.guards.count == 1
                && restored.state.records[other.id]?.poolID == pool.id)
            print("Pool check: one Codex guard owns two session records after reload")

            let bTurn = try await f.start(.commandApproval, thread: id)
            try await f.waitForFlag("waitingOnApproval", on: id)
            let second = try CodexConnection(f.env, endpoint: f.owner.endpoint)
            defer { second.close() }
            try await second.connect()
            try await second.configureRemoteManagement(sessionID: UUID().uuidString, target: other)
            try await f.wait("second channel") { second.remotePrompts.count == 1 }
            let b = try #require(second.remotePrompts.first)
            try #require(b.turnID == bTurn && b.target == other && b.kind == .commandApproval)
            for (p, expected) in [(a, Activity.answer), (b, .approval)] {
                let row = try await SessionCheck.metadata(f.owner, p.target.thread)
                let status = try #require(row["status"] as? JSON)
                let turn = try #require(try await SessionCheck.history(f.owner, p.target.thread).first)
                #expect(ThreadDecoder.activity(status, turn: turn) == expected)
                #expect(turn["id"] as? String == p.turnID)
            }
            let answer = f.action(a, .answers(["q1": ["Beta"]]))
            await #expect(throws: RemoteActionError.unknownPrompt) { _ = try await second.respondToRemote(answer) }
            _ = try await f.remote.respondToRemote(answer)
            try await f.complete(a, answer)
            try await f.waitForFlag("waitingOnApproval", on: id)
            #expect(second.remotePrompts.first?.id == b.id && second.remoteWriteAttempts == 0)
            let cancel = RemoteActionRequest(
                claimantID: "test", sessionID: b.sessionID, threadID: id, turnID: bTurn,
                promptID: b.id, expectedRevision: b.revision, decision: .cancel)
            _ = try await second.respondToRemote(cancel)
            try await f.wait("second cancellation") {
                (try? second.remoteLedgerSnapshot().receipt(operationID: cancel.id))?.resolutionSource == .cancelled
            }
            #expect(try await SessionCheck.history(f.owner, id).first?["status"] as? String == "interrupted")
            #expect(
                f.terminals[a.turnID] == "completed" && f.remote.remoteWriteAttempts == 1
                    && second.remoteWriteAttempts == 1)
            #expect(try f.answers(a) == ["q1": ["Beta"]])
            print(
                "Two channels: A waiting for input then completed, B waiting for approval then interrupted, cross-write rejected"
            )
        }
    }

    @Test func storedAnswerAndFollowupCanBeReadFromAnotherConnection() async throws {
        try await RemoteFixture.run { f in
            let p = try await f.joinWaiting()
            let id = f.target.thread
            func message(_ text: String) -> JSON {
                [
                    "id": "msg_" + UUID().uuidString, "type": "message", "role": "assistant", "phase": "final_answer",
                    "content": [["type": "output_text", "text": text]],
                ]
            }
            f.service.items.append(message("first result"))
            let answer = f.action(p, .answers(["q1": ["Alpha"]]))
            _ = try await f.remote.respondToRemote(answer)
            try await f.complete(p, answer)
            let first = try #require(try await SessionCheck.history(f.remote, id).first)
            #expect(SessionCheck.finalText(first) == "first result")
            let note = "Follow up " + UUID().uuidString
            let client = UUID()
            f.service.items.append(message("second result"))
            let next = try await SessionCheck.textTurn(f.remote, id, note, client: client)
            try await f.wait("follow-up completion") { f.terminals[next] == "completed" }
            f.remote.close()
            let reader = try CodexConnection(f.env, endpoint: f.owner.endpoint)
            defer { reader.close() }
            try await reader.connect()
            let turns = try await SessionCheck.history(reader, id)
            try #require(turns.count == 2 && turns.compactMap { $0["id"] as? String } == [next, p.turnID])
            try SessionCheck.requireSingleUserMessage(turns[0], client: client, text: note)
            #expect(turns.compactMap(SessionCheck.finalText) == ["second result", "first result"])
            #expect(f.service.posts == 3)
            print("Stored history: two turns, one follow-up message with matching client ID and two final answers")
        }
    }

    @Test func asyncOptionsAreMessagesAndTheReplyIsANewTurn() async throws {
        try await RemoteFixture.run { f in
            let id = f.target.thread
            let data = try JSONSerialization.data(withJSONObject: [
                "questions": [["title": "Test?", "options": ["Alpha", "Beta"]] as JSON]
            ])
            f.service.items += [
                [
                    "type": "function_call", "name": "request_user_input_async", "call_id": "call_" + UUID().uuidString,
                    "arguments": String(decoding: data, as: UTF8.self),
                ],
                [
                    "type": "message", "id": "msg_end", "role": "assistant", "phase": "final_answer",
                    "content": [["type": "output_text", "text": ""]],
                ],
            ]
            // The provider stays on localhost. This model name selects the CLI's async tool schema.
            let turn = try await SessionCheck.textTurn(
                f.owner, id, "ask", mode: "plan", model: "gpt-6.3-astra")
            try await f.wait("async message") { f.terminals[turn] == "completed" }
            try await f.attach()
            let first = try #require(try await SessionCheck.history(f.remote, id).first)
            let options = try #require(SessionCheck.choices(first))
            try #require(options == ["Alpha", "Beta"] && first["id"] as? String == turn)
            #expect(SessionCheck.finalText(first) == nil)
            #expect(f.remote.remotePrompts.isEmpty && f.remote.remoteWriteAttempts == 0)
            let selected = options[1]
            let client = UUID()
            let next = try await SessionCheck.textTurn(f.remote, id, selected, client: client)
            try await f.wait("answer as a message") { f.terminals[next] == "completed" }
            let turns = try await SessionCheck.history(f.owner, id)
            try #require(turns.count == 2 && turns.compactMap { $0["id"] as? String } == [next, turn])
            try SessionCheck.requireSingleUserMessage(turns[0], client: client, text: selected)
            #expect(f.remote.remoteWriteAttempts == 0 && f.service.posts == 3)
            print("Stored history: async options are not a final result, explicit reply is a new turn")
        }
    }

    @Test func disposableThreadCanBeNamedArchivedRestoredAndDeleted() async throws {
        try await RemoteFixture.run { f in
            let a = try await f.joinWaiting()
            let id = try await freshThread(f)
            let label = "Disposable " + UUID().uuidString
            let client = UUID()
            let turn = try await SessionCheck.textTurn(f.owner, id, label, client: client)
            try await SessionCheck.wait("disposable turn") {
                let row = try await SessionCheck.history(f.owner, id).first
                return row?["id"] as? String == turn
                    && ["completed", "failed", "interrupted"].contains(row?["status"] as? String)
            }
            let initial = try #require(try await SessionCheck.history(f.remote, id).first)
            print(
                "Lifecycle: initial status", initial["status"] as? String ?? "unknown", "provider posts",
                f.service.posts)
            try #require(initial["id"] as? String == turn && initial["status"] as? String == "completed")
            try SessionCheck.requireSingleUserMessage(initial, client: client, text: label)
            let title = "LongRun temporary sample"
            _ = try await f.owner.request("thread/name/set", ["threadId": id, "name": title])
            try await SessionCheck.wait("renamed index") {
                try await SessionCheck.entry(f.remote, id)?["name"] as? String == title
            }
            print("Lifecycle: created, named, listed and read")
            _ = try await f.owner.request("thread/archive", ["threadId": id])
            try await SessionCheck.wait("archived listing") {
                let active = try await SessionCheck.entry(f.remote, id)
                let archived = try await SessionCheck.entry(f.remote, id, archived: true)
                return active == nil && archived != nil
            }
            print("Lifecycle: moved from active to archived")
            _ = try await f.owner.request("thread/unarchive", ["threadId": id])
            try await SessionCheck.wait("restored listing") {
                let active = try await SessionCheck.entry(f.remote, id)
                let archived = try await SessionCheck.entry(f.remote, id, archived: true)
                return active != nil && archived == nil
            }
            let restored = try #require(try await SessionCheck.history(f.remote, id).first)
            try #require(restored["id"] as? String == turn)
            try SessionCheck.requireSingleUserMessage(restored, client: client, text: label)
            print("Lifecycle: restored with the same thread ID, turn and user message")

            // Deletion is confined to the new signed-out test profile and the single leaf created above.
            let row = try await SessionCheck.metadata(f.owner, id)
            guard f.env.test, id != a.target.thread, row["modelProvider"] as? String == "fixture",
                try await f.owner.isSignedOut(), try await f.remote.isSignedOut(),
                try Endpoint.current(f.env) == f.owner.endpoint, f.owner.profile.id == f.env.id,
                let path = row["path"] as? String,
                URL(fileURLWithPath: path).resolvingSymlinksInPath().path.hasPrefix(
                    f.env.home.resolvingSymlinksInPath().path + "/")
            else { throw CodexIssue.ownership }
            _ = try await f.owner.request("thread/delete", ["threadId": id])
            try await SessionCheck.wait("deleted listings") {
                let active = try await SessionCheck.entry(f.remote, id)
                let archived = try await SessionCheck.entry(f.remote, id, archived: true)
                return active == nil && archived == nil && !FileManager.default.fileExists(atPath: path)
            }
            await #expect(throws: CodexIssue.rejected) {
                _ = try await f.remote.request("thread/read", ["threadId": id])
            }
            try await f.waitForFlag("waitingOnUserInput", on: a.target.thread)
            let answer = f.action(a, .answers(["q1": ["Beta"]]))
            _ = try await f.remote.respondToRemote(answer)
            try await f.complete(a, answer)
            #expect(try f.answers(a) == ["q1": ["Beta"]])
            print(
                "Lifecycle: deleted only the new sample, index, file and readback absent, other pending thread completed"
            )
        }
    }
}

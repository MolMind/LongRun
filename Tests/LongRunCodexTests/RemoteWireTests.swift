import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

@MainActor struct RemoteWireTests {
    private let target = Target(
        environment: .isolated(UUID()), host: "host", account: "fixture",
        workspace: PrivateFiles.fingerprint("/"), thread: "thread")
    private let generation = UUID()

    private func parse(_ method: String, _ fields: JSON, preview: String? = nil) throws -> RemotePrompt? {
        var params: JSON = ["threadId": target.thread, "turnId": "turn", "itemId": "item"]
        params.merge(fields) { _, new in new }
        return try RemoteWire.prompt(
            method: method, id: .integer(0), params: params, sessionID: "session", target: target,
            generation: generation, filePreview: preview)
    }

    @Test func typedIdentifiersAndRepliesDoNotBecomeNewRPCs() throws {
        for id in [RemoteRequestID.integer(0), .string("0"), .integer(Int64.max), .string("q-17")] {
            let bytes = try JSONEncoder().encode(id)
            #expect(try JSONDecoder().decode(RemoteRequestID.self, from: bytes) == id)
            for (decision, value) in [(RemoteDecision.approve, "accept"), (.reject, "decline"), (.cancel, "cancel")] {
                let reply = try RemoteWire.response(id, decision: decision)
                let object = try #require(try JSONSerialization.jsonObject(with: reply) as? JSON)
                #expect(RemoteWire.identifier(object["id"]) == id)
                #expect(Set(object.keys) == ["id", "result"])
                #expect(object["result"] as? [String: String] == ["decision": value])
            }
        }
        for value: Any in [false, true, NSNull(), 2.25, "", "  ", ["id": 2]] as [Any] {
            #expect(RemoteWire.identifier(value) == nil)
        }
        #expect(RemoteWire.identifier(0) != RemoteWire.identifier("0"))
    }

    @Test func unsupportedPrivilegesAndSecretInputsStayLocal() throws {
        let command = "item/commandExecution/requestApproval"
        var raw: JSON = ["command": "/usr/bin/printf OK", "cwd": "/"]
        raw["availableDecisions"] = ["acceptForSession", ["acceptWithExecpolicyAmendment": [:]], "decline"] as [Any]
        let prompt = try #require(try parse(command, raw))
        #expect(prompt.allowedDecisions == [.reject])
        raw["availableDecisions"] = ["acceptForSession"]
        #expect(try parse(command, raw) == nil)
        raw["availableDecisions"] = ["accept", "cancel"]
        for key in ["additionalPermissions", "networkApprovalContext"] {
            var extended = raw
            extended[key] = ["test": true]
            #expect(try parse(command, extended) == nil)
        }
        raw["kind"] = "network"
        #expect(try parse(command, raw) == nil)
        #expect(try parse("item/permissions/requestApproval", [:]) == nil)
        #expect(try parse("item/fileChange/requestApproval", ["grantRoot": "/"], preview: "patch") == nil)
        let question = "item/tool/requestUserInput"
        var secret: JSON = ["id": "q", "header": "Q", "question": "Value", "isSecret": true]
        #expect(try parse(question, ["questions": [secret]]) == nil)
        secret["isSecret"] = false
        #expect(try parse(question, ["isBlocking": false, "questions": [secret]]) == nil)
        #expect(try parse(question, ["threadId": "other", "questions": [secret]]) == nil)
        #expect(try parse(question, ["questions": [secret]])?.questions.first?.isOther == true)
    }

    @Test func fileApprovalWithoutMatchingPreviewCannotAccept() throws {
        let method = "item/fileChange/requestApproval"
        let p = try #require(try parse(method, [:]))
        #expect(p.allowedDecisions == [.reject, .cancel])
        let preview = try #require(try parse(method, [:], preview: "add file.txt\n+sample"))
        #expect(preview.allowedDecisions.contains(.approve))
        #expect(preview.revision != p.revision)
        #expect(
            RemoteWire.filePreview([["path": "a", "kind": ["type": "add"]] as JSON], workspace: URL.temporaryDirectory)
                == nil)
    }

    private func withSession(_ body: (RemoteSession) throws -> Void) throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try PrivateFiles.directory(folder)
        let scope = RemoteScope(directory: folder, workspace: folder.appending(path: "work"), source: .localFixture)
        try PrivateFiles.directory(scope.workspace)
        let session = try RemoteSession(sessionID: "session", target: target, scope: scope)
        session.ready = true
        try body(session)
    }

    @Test func typedResolutionCannotCloseAnUnrelatedOrReplayedRequest() throws {
        try withSession { (session: RemoteSession) throws in
            let method = "item/tool/requestUserInput"
            let question: JSON = ["id": "q", "header": "Choose", "question": "Value"]
            let fields: JSON = ["threadId": "thread", "turnId": "turn", "itemId": "item", "questions": [question]]
            #expect(try session.receive(method: method, id: 0, params: fields).count == 1)
            #expect(try session.receive(method: method, id: 0, params: fields).isEmpty)
            #expect(try session.receive(method: method, id: nil, params: fields).isEmpty)
            let resolved = "serverRequest/resolved"
            #expect(
                try session.receive(method: resolved, id: nil, params: ["requestId": 0, "threadId": "other"]).isEmpty)
            var second = fields
            second["itemId"] = "second"
            #expect(try session.receive(method: method, id: "0", params: second).count == 1)
            #expect(session.ledger.pending.count == 2)
            let correct: JSON = ["threadId": "thread", "requestId": 0]
            #expect(try session.receive(method: resolved, id: nil, params: correct).count == 1)
            #expect(try session.receive(method: resolved, id: nil, params: correct).isEmpty)
            #expect(try session.receive(method: method, id: 0, params: fields).isEmpty)
            #expect(session.ledger.pending.first?.requestID == .string("0"))
            let stringID: JSON = ["requestId": "0", "threadId": "thread"]
            #expect(try session.receive(method: resolved, id: nil, params: stringID).count == 1)
            #expect(try session.receive(method: method, id: "0", params: second).isEmpty)
            #expect(session.ledger.pending.isEmpty)
            // A cleanup notification can race a replay during join.
            _ = try session.receive(method: resolved, id: nil, params: ["requestId": 42, "threadId": "thread"])
            #expect(try session.receive(method: method, id: 42, params: fields).isEmpty)
        }
    }

    @Test func changedPatchRetiresTheEarlierClaim() throws {
        try withSession { (session: RemoteSession) throws in
            var fields: JSON = ["threadId": "thread", "turnId": "turn", "itemId": "patch"]
            let path = session.scope.workspace.appending(path: "file").path
            func change(_ text: String) -> JSON { ["path": path, "kind": ["type": "add"], "diff": text] }
            let update = "item/fileChange/patchUpdated"
            fields["changes"] = [change("v1")]
            _ = try session.receive(method: update, id: nil, params: fields)
            _ = try session.receive(method: "item/fileChange/requestApproval", id: 1, params: fields)
            let p = try #require(session.ledger.pending.first)
            #expect(p.allowedDecisions.contains(.approve))
            _ = try session.claim(
                promptID: p.id, claimantID: "phone", sessionID: p.sessionID,
                threadID: p.target.thread, turnID: p.turnID, expectedRevision: p.revision)
            fields["changes"] = [change("v2")]
            #expect(try session.receive(method: update, id: nil, params: fields).count == 1)
            #expect(session.ledger.pending.isEmpty)
            #expect(session.ledger.prompts[p.id]?.resolutionSource == .cancelled)
        }
    }

    @Test func dailyAndUnboundChannelsNeverAcquireWriteAuthority() async throws {
        for readOnly in [true, false] {
            let channel = CodexChannel(stream: Stdio(configure: Process()), readOnly: readOnly)
            defer { channel.close() }
            await #expect(throws: CodexIssue.ownership) {
                try await channel.configureRemoteManagement(sessionID: "s", target: target)
            }
            let action = RemoteActionRequest(
                claimantID: "phone", sessionID: "s", threadID: "t", turnID: "turn", promptID: UUID(),
                expectedRevision: "current", decision: .approve)
            await #expect(throws: CodexIssue.ownership) { _ = try await channel.respondToRemote(action) }
            #expect(channel.remoteWriteAttempts == 0)
        }
    }
}

extension RemoteWireTests {
    @Test func anApprovalCannotGrantChangesOutsideTheWorkspace() throws {
        try withSession { session in
            let root = session.scope.workspace
            let outside = root.deletingLastPathComponent().appending(path: "outside")
            try PrivateFiles.directory(outside)
            let link = root.appending(path: "alias")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            func preview(_ path: String, move: String? = nil) -> String? {
                var kind: JSON = ["type": "update"]
                if let move { kind["move_path"] = move }
                return RemoteWire.filePreview([["path": path, "kind": kind, "diff": "+ok"] as JSON], workspace: root)
            }
            let valid = root.appending(path: "file").path
            #expect(preview(valid) != nil)
            #expect(preview(root.path + "/../outside/file") == nil)
            #expect(preview(outside.appending(path: "file").path) == nil)
            #expect(preview(valid, move: outside.appending(path: "file").path) == nil)
            #expect(preview(link.appending(path: "file").path) == nil)
            #expect(
                try RemoteWire.prompt(
                    method: "item/fileChange/requestApproval", id: .integer(1),
                    params: ["threadId": "thread", "turnId": "turn", "itemId": "patch"],
                    sessionID: "session", target: target, generation: generation, filePreview: "patch",
                    mayApprove: false
                )?.allowedDecisions == [.reject, .cancel])
        }
    }
}

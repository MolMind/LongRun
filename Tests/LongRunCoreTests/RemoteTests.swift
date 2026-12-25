import Foundation
import LongRunCore
import Testing

@MainActor struct RemoteTests {
    private let profile = UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!
    private let target: Target

    init() {
        target = Target(
            environment: .isolated(profile), host: "fixture-host", account: "fixture-account",
            workspace: "fixture-workspace", thread: "fixture-thread")
    }

    private func prompt(
        _ kind: RemotePromptKind = .question, revision: String = "rev-1", id: UUID = UUID()
    ) -> RemotePrompt {
        RemotePrompt(
            id: id, requestID: .string("request-1"), sessionID: "session-1", target: target, turnID: "turn-1",
            itemID: "item-1", kind: kind,
            title: "Need a decision", body: "Choose the next step",
            questions: kind == .question
                ? [
                    RemoteQuestion(
                        id: "question-1", header: "Choose", question: "Which?",
                        options: ["A", "B"].map { .init(label: $0, description: $0) }, isOther: false)
                ] : [], allowedDecisions: kind == .question ? [] : [.approve, .reject, .cancel], revision: revision,
            createdAt: Date(timeIntervalSince1970: 100))
    }

    private func answer(
        _ prompt: RemotePrompt, operation: UUID = UUID(), claimant: String = "phone-1",
        revision: String? = nil, decision: RemoteDecision = .answers(["question-1": ["A"]])
    ) -> RemoteActionRequest {
        RemoteActionRequest(
            id: operation, claimantID: claimant, sessionID: prompt.sessionID, threadID: prompt.target.thread,
            turnID: prompt.turnID, promptID: prompt.id, expectedRevision: revision ?? prompt.revision,
            decision: decision, submittedAt: Date(timeIntervalSince1970: 101))
    }

    @Test func questionAnswerIsCommittedDeliveredObservedAndIdempotent() throws {
        let item = prompt()
        var ledger = RemotePromptLedger()
        try ledger.register(item)
        try ledger.claim(
            promptID: item.id, claimantID: "phone-1", sessionID: item.sessionID, threadID: item.target.thread,
            turnID: item.turnID, expectedRevision: item.revision)
        let operation = UUID()
        let request = answer(item, operation: operation)
        let committed = try ledger.apply(request, at: Date(timeIntervalSince1970: 102))
        guard case .committed(let receipt) = committed else { Issue.record("expected committed"); return }
        #expect(receipt.state == .committed)
        #expect(receipt.requestID == item.requestID)
        #expect(receipt.decision == request.decision)
        let committedWire = try JSONEncoder().encode(committed)
        #expect(try JSONDecoder().decode(RemoteActionResult.self, from: committedWire) == committed)
        let delivered = try ledger.markDelivered(operation, at: Date(timeIntervalSince1970: 103))
        #expect(delivered.state == .delivered)
        let observed = try ledger.markObserved(operation, at: Date(timeIntervalSince1970: 104))
        #expect(observed.state == .observed)
        guard case .duplicate(let duplicate) = try ledger.apply(request, at: Date(timeIntervalSince1970: 105))
        else { Issue.record("expected duplicate"); return }
        #expect(duplicate.state == .observed)

        let encoded = try JSONEncoder().encode(ledger)
        let restored = try JSONDecoder().decode(RemotePromptLedger.self, from: encoded)
        #expect(restored == ledger)
        #expect(try restored.receipt(operationID: operation) == observed)
        #expect(restored.pending.isEmpty)
    }

    @Test func approvalAndQuestionCannotCrossTheirDecisionShapes() throws {
        for type in ["approve", "reject", "cancel"] {
            let mixed = Data(#"{"type":"\#(type)","answers":{"q":["yes"]}}"#.utf8)
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(RemoteDecision.self, from: mixed) }
        }
        var ledger = RemotePromptLedger()
        let approval = prompt(.commandApproval)
        try ledger.register(approval)
        try ledger.claim(
            promptID: approval.id, claimantID: "phone-1", sessionID: approval.sessionID,
            threadID: approval.target.thread, turnID: approval.turnID, expectedRevision: approval.revision)
        #expect(throws: RemoteActionError.invalidDecision) {
            try ledger.apply(answer(approval))
        }
        let reject = answer(approval, decision: .reject)
        guard case .committed = try ledger.apply(reject) else { Issue.record("expected approval commit"); return }
    }

    @Test func staleScopeAndSecondClaimAreRejectedBeforeCommit() throws {
        var ledger = RemotePromptLedger()
        let item = prompt()
        try ledger.register(item)
        try ledger.claim(
            promptID: item.id, claimantID: "phone-1", sessionID: item.sessionID,
            threadID: item.target.thread, turnID: item.turnID, expectedRevision: item.revision)
        #expect(throws: RemoteActionError.claimedByOther) {
            try ledger.claim(
                promptID: item.id, claimantID: "phone-2", sessionID: item.sessionID,
                threadID: item.target.thread, turnID: item.turnID, expectedRevision: item.revision)
        }
        #expect(throws: RemoteActionError.staleRevision) {
            try ledger.apply(answer(item, claimant: "phone-1", revision: "rev-old"))
        }
        #expect(throws: RemoteActionError.wrongScope) {
            try ledger.apply(
                RemoteActionRequest(
                    claimantID: "phone-1", sessionID: item.sessionID, threadID: "wrong-thread",
                    turnID: item.turnID, promptID: item.id, expectedRevision: item.revision,
                    decision: .answers(["question-1": ["A"]])))
        }
        #expect(ledger.prompts[item.id]?.state == .claimed)
        #expect(ledger.prompts[item.id]?.decision == nil)
    }

    @Test func computerFirstResolutionMakesLateMobileActionHarmless() throws {
        var ledger = RemotePromptLedger()
        let item = prompt(.fileApproval)
        try ledger.register(item)
        let resolved = try ledger.markExternallyResolved(
            promptID: item.id, sessionID: item.sessionID, threadID: item.target.thread,
            turnID: item.turnID, revision: item.revision, source: .desktop,
            at: Date(timeIntervalSince1970: 102))
        #expect(resolved.state == .resolved)
        guard case .alreadyResolved(let late) = try ledger.apply(answer(item, decision: .approve))
        else { Issue.record("expected already resolved"); return }
        #expect(late.resolutionSource == .desktop)
        #expect(ledger.prompts[item.id]?.decision == nil)
    }

    @Test func failedDeliveryCannotBeRetriedWithAnotherOperation() throws {
        var ledger = RemotePromptLedger()
        let item = prompt(.commandApproval)
        try ledger.register(item)
        let operation = UUID()
        let request = answer(item, operation: operation, decision: .approve)
        guard case .committed = try ledger.apply(request) else { Issue.record("expected committed"); return }
        let committedAgain = try ledger.apply(request)
        guard case .duplicate = committedAgain else { Issue.record("expected duplicate"); return }
        let second = answer(item, operation: UUID(), claimant: "phone-2", decision: .approve)
        guard case .alreadyResolved(let receipt) = try ledger.apply(second) else {
            Issue.record("expected already resolved")
            return
        }
        #expect(receipt.operationID == operation)
        #expect(receipt.state == .committed)
        #expect(receipt.decision == nil)
        #expect(try ledger.receipt(operationID: operation).decision == .approve)
    }
}

extension RemoteTests {
    @Test func repeatedRequestAndChangedContentDoNotCreateNewPrompts() throws {
        let first = prompt()
        var ledger = RemotePromptLedger()
        try ledger.register(first)
        #expect(try ledger.register(prompt()).id == first.id)
        #expect(throws: RemoteActionError.promptConflict) { try ledger.register(prompt(revision: "edited")) }
        #expect(throws: RemoteActionError.promptConflict) { try ledger.register(prompt(.fileApproval, id: first.id)) }
        #expect(ledger.pending == [first])
        for decision in [
            RemoteDecision.answers(["question-1": ["not an option"]]), .answers(["question-1": ["A", "B"]]),
            .answers(["wrong": ["A"]]), .answers(["question-1": [" "]]), .answers(["question-1": []]), .cancel,
        ] {
            #expect(throws: RemoteActionError.invalidDecision) { try ledger.apply(answer(first, decision: decision)) }
        }
        #expect(ledger.pending == [first])
    }

    @Test func restoredReceiptStillChecksClaimantScopeRevisionAndDecision() throws {
        var ledger = RemotePromptLedger()
        let p = prompt()
        try ledger.register(p)
        let first = answer(p)
        _ = try ledger.apply(first)
        var saved = try JSONDecoder().decode(RemotePromptLedger.self, from: JSONEncoder().encode(ledger.checkpoint))
        #expect(saved.prompts[p.id]?.decision == nil && saved.prompts[p.id]?.claimantID == nil)
        #expect(throws: RemoteActionError.unknownOperation) {
            try saved.apply(answer(p, operation: first.id, claimant: "tablet"))
        }
        #expect(throws: RemoteActionError.unknownOperation) {
            try saved.apply(answer(p, operation: first.id, decision: .answers(["question-1": ["B"]])))
        }
        #expect(throws: RemoteActionError.staleRevision) {
            try saved.apply(answer(p, operation: first.id, revision: "other"))
        }
        for (session, thread, turn) in [
            ("other", p.target.thread, p.turnID), (p.sessionID, "other", p.turnID),
            (p.sessionID, p.target.thread, "other"),
        ] {
            #expect(throws: RemoteActionError.wrongScope) {
                try saved.apply(
                    RemoteActionRequest(
                        id: first.id, claimantID: first.claimantID, sessionID: session, threadID: thread,
                        turnID: turn, promptID: p.id, expectedRevision: p.revision, decision: first.decision))
            }
        }
        guard case .duplicate(let receipt) = try saved.apply(first) else {
            Issue.record("A repeated operation was not recognized")
            return
        }
        #expect(receipt.state == .committed && receipt.decision == nil)
        #expect(saved == ledger.checkpoint)
    }

    @Test func resolutionBeforeSendCompletionDoesNotFabricateADelivery() throws {
        let p = prompt()
        var ledger = RemotePromptLedger()
        try ledger.register(p)
        let action = answer(p)
        _ = try ledger.apply(action)
        let resolved = try ledger.markExternallyResolved(
            promptID: p.id, sessionID: p.sessionID, threadID: p.target.thread, turnID: p.turnID,
            revision: p.revision, source: .codex)
        #expect(resolved.resolvedAt != nil && resolved.deliveredAt == nil && resolved.observedAt == nil)
        let observed = try ledger.markObserved(action.id)
        #expect(observed.deliveredAt == nil && observed.observedAt != nil && observed.state == .committed)
        let delivered = try ledger.markDelivered(action.id)
        #expect(delivered.state == .observed && delivered.deliveredAt != nil)
        #expect(try ledger.markDelivered(action.id) == delivered)
        #expect(try ledger.markObserved(action.id) == delivered)
    }
}

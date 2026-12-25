import Foundation

/// The three user-facing operations have different Codex request lifecycles.
package enum RemotePromptKind: String, Codable, Equatable, Sendable {
    case question
    case commandApproval
    case fileApproval
}

/// A decision is deliberately separate from a normal user message. A question
/// is answered through its original request, while an approval is a decision on
/// a pending command or file change.
package enum RemoteDecision: Codable, Equatable, Sendable {
    case answers([String: [String]])
    case approve
    case reject
    case cancel

    private enum CodingKeys: String, CodingKey { case type, answers }
    private enum Kind: String, Codable { case answers, approve, reject, cancel }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .type)
        guard kind == .answers || !container.contains(.answers) else {
            throw DecodingError.dataCorruptedError(
                forKey: .answers, in: container, debugDescription: "Approval decisions cannot carry answers.")
        }
        switch kind {
        case .answers: self = .answers(try container.decode([String: [String]].self, forKey: .answers))
        case .approve: self = .approve
        case .reject: self = .reject
        case .cancel: self = .cancel
        }
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .answers(let answers):
            try container.encode(Kind.answers, forKey: .type)
            try container.encode(answers, forKey: .answers)
        case .approve: try container.encode(Kind.approve, forKey: .type)
        case .reject: try container.encode(Kind.reject, forKey: .type)
        case .cancel: try container.encode(Kind.cancel, forKey: .type)
        }
    }

    fileprivate func fingerprint(claimant: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return PrivateFiles.fingerprint(claimant, try encoder.encode(self).base64EncodedString())
    }
}

/// App Server IDs are opaque. In particular 0 and "0" address different requests.
package enum RemoteRequestID: Codable, Hashable, Sendable {
    case integer(Int64)
    case string(String)

    package init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let number = try? value.decode(Int64.self) {
            self = .integer(number)
        } else {
            self = .string(try value.decode(String.self))
        }
    }

    package func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .integer(let number): try value.encode(number)
        case .string(let text): try value.encode(text)
        }
    }
}

package struct RemoteQuestion: Codable, Equatable, Sendable {
    package struct Option: Codable, Equatable, Sendable {
        package let label: String
        package let description: String
        package init(label: String, description: String) {
            self.label = label
            self.description = description
        }
    }

    package let id: String
    package let header: String
    package let question: String
    package let options: [Option]
    package let isOther: Bool

    package init(id: String, header: String, question: String, options: [Option], isOther: Bool) {
        self.id = id
        self.header = header
        self.question = question
        self.options = options
        self.isOther = isOther
    }

    fileprivate var valid: Bool {
        !id.isBlank && !question.isBlank && (isOther || !options.isEmpty)
            && options.allSatisfy { !$0.label.isBlank } && Set(options.map(\.label)).count == options.count
    }

    fileprivate func accepts(_ values: [String]?) -> Bool {
        guard let values, values.count == 1, let value = values.first, !value.isBlank,
            value.utf8.count <= 16_384
        else { return false }
        return isOther || options.contains { $0.label == value }
    }
}

private extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

package enum RemotePromptState: String, Codable, Equatable, Sendable {
    case pending
    case claimed
    case committed
    case delivered
    case observed
    case resolved
}

package enum RemoteResolutionSource: String, Codable, Equatable, Sendable {
    case desktop
    case codex
    case cancelled
    case failed
}

package struct RemotePrompt: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    /// The request identifier allocated by the Codex App Server.
    package let requestID: RemoteRequestID
    package let sessionID: String
    package let target: Target
    package let turnID: String
    package let itemID: String
    package let kind: RemotePromptKind
    package fileprivate(set) var title: String
    package fileprivate(set) var body: String
    package fileprivate(set) var questions: [RemoteQuestion]
    package fileprivate(set) var allowedDecisions: [RemoteDecision]
    package let revision: String
    package let createdAt: Date
    package fileprivate(set) var state: RemotePromptState
    package fileprivate(set) var claimantID: String?
    package fileprivate(set) var operationID: UUID?
    package fileprivate(set) var decision: RemoteDecision?
    package fileprivate(set) var resolutionSource: RemoteResolutionSource?
    package fileprivate(set) var committedAt: Date?
    package fileprivate(set) var deliveredAt: Date?
    package fileprivate(set) var resolvedAt: Date?
    package fileprivate(set) var observedAt: Date?
    fileprivate var decisionFingerprint: String?

    package init(
        id: UUID = UUID(), requestID: RemoteRequestID, sessionID: String, target: Target,
        turnID: String, itemID: String, kind: RemotePromptKind,
        title: String = "", body: String = "", questions: [RemoteQuestion] = [],
        allowedDecisions: [RemoteDecision] = [], revision: String, createdAt: Date = Date()
    ) {
        self.id = id
        self.requestID = requestID
        self.sessionID = sessionID
        self.target = target
        self.turnID = turnID
        self.itemID = itemID
        self.kind = kind
        self.title = title
        self.body = body
        self.questions = questions
        self.allowedDecisions = allowedDecisions
        self.revision = revision
        self.createdAt = createdAt
        state = .pending
    }

    fileprivate var valid: Bool {
        if case .string(let text) = requestID, text.isBlank { return false }
        guard !sessionID.isBlank, target.identified, !turnID.isBlank, !itemID.isBlank, !revision.isBlank,
            state == .pending, claimantID == nil, operationID == nil, decision == nil
        else { return false }
        switch kind {
        case .question:
            return !questions.isEmpty && questions.allSatisfy(\.valid)
                && Set(questions.map(\.id)).count == questions.count && allowedDecisions.isEmpty
        case .fileApproval, .commandApproval:
            return questions.isEmpty && !allowedDecisions.isEmpty
                && allowedDecisions.allSatisfy { [.approve, .reject, .cancel].contains($0) }
        }
    }

    fileprivate func allows(_ choice: RemoteDecision) -> Bool {
        if case .answers(let answers) = choice {
            return kind == .question && answers.count == questions.count && !questions.isEmpty
                && questions.allSatisfy { $0.accepts(answers[$0.id]) }
        }
        return kind != .question && allowedDecisions.contains(choice)
    }

    fileprivate var actionable: Bool { state == .pending || state == .claimed }
}

package struct RemoteActionRequest: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    package let claimantID: String
    package let sessionID: String
    package let threadID: String
    package let turnID: String
    package let promptID: UUID
    package let expectedRevision: String
    package let decision: RemoteDecision
    package let submittedAt: Date

    package init(
        id: UUID = UUID(), claimantID: String, sessionID: String, threadID: String, turnID: String,
        promptID: UUID, expectedRevision: String, decision: RemoteDecision, submittedAt: Date = Date()
    ) {
        self.id = id
        self.claimantID = claimantID
        self.sessionID = sessionID
        self.threadID = threadID
        self.turnID = turnID
        self.promptID = promptID
        self.expectedRevision = expectedRevision
        self.decision = decision
        self.submittedAt = submittedAt
    }
}

package struct RemoteActionReceipt: Codable, Equatable, Sendable {
    package let operationID: UUID?
    package let promptID: UUID
    package let requestID: RemoteRequestID
    package let threadID: String
    package let turnID: String
    package let itemID: String
    package let sessionID: String
    package let state: RemotePromptState
    package let decision: RemoteDecision?
    package let committedAt: Date?
    package let deliveredAt: Date?
    package let resolvedAt: Date?
    package let observedAt: Date?
    package let resolutionSource: RemoteResolutionSource?
}

package enum RemoteActionResult: Codable, Equatable, Sendable {
    case committed(RemoteActionReceipt)
    case duplicate(RemoteActionReceipt)
    case alreadyResolved(RemoteActionReceipt)

    private enum CodingKeys: String, CodingKey { case type, receipt }
    private enum Kind: String, Codable { case committed, duplicate, alreadyResolved }

    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let receipt = try container.decode(RemoteActionReceipt.self, forKey: .receipt)
        switch try container.decode(Kind.self, forKey: .type) {
        case .committed: self = .committed(receipt)
        case .duplicate: self = .duplicate(receipt)
        case .alreadyResolved: self = .alreadyResolved(receipt)
        }
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .committed(let receipt):
            try container.encode(Kind.committed, forKey: .type)
            try container.encode(receipt, forKey: .receipt)
        case .duplicate(let receipt):
            try container.encode(Kind.duplicate, forKey: .type)
            try container.encode(receipt, forKey: .receipt)
        case .alreadyResolved(let receipt):
            try container.encode(Kind.alreadyResolved, forKey: .type)
            try container.encode(receipt, forKey: .receipt)
        }
    }
}

package enum RemoteActionError: Error, Equatable, Sendable {
    case invalidPrompt
    case promptConflict
    case unknownPrompt
    case wrongScope
    case staleRevision
    case claimedByOther
    case notPending
    case invalidDecision
    case unknownOperation
}

/// Host-side source of truth for mobile questions and approvals.
///
/// `apply` commits the decision before the caller writes to Codex. Persist this
/// value before making the external request. A failed or lost write stays
/// committed and is reported as uncertain by the caller, so a retry cannot
/// create a second Codex response.
package struct RemotePromptLedger: Codable, Equatable, Sendable {
    package private(set) var prompts: [UUID: RemotePrompt] = [:]

    package init() {}

    package var pending: [RemotePrompt] {
        prompts.values.filter(\.actionable).sorted { $0.createdAt < $1.createdAt }
    }

    @discardableResult
    package mutating func register(_ prompt: RemotePrompt) throws -> RemotePrompt {
        guard prompt.valid else { throw RemoteActionError.invalidPrompt }
        if let existing = prompts[prompt.id]
            ?? prompts.values.first(where: {
                $0.requestID == prompt.requestID && $0.target == prompt.target && $0.sessionID == prompt.sessionID
            })
        {
            // Replayed requests cannot change scope or reopen a previously committed operation.
            guard existing.requestID == prompt.requestID, existing.target == prompt.target,
                existing.sessionID == prompt.sessionID, existing.turnID == prompt.turnID,
                existing.itemID == prompt.itemID, existing.kind == prompt.kind,
                !existing.actionable
                    || (existing.revision == prompt.revision
                        && existing.questions == prompt.questions
                        && existing.allowedDecisions == prompt.allowedDecisions
                        && existing.title == prompt.title && existing.body == prompt.body)
            else { throw RemoteActionError.promptConflict }
            return existing
        }
        prompts[prompt.id] = prompt
        return prompt
    }

    private func checked(
        _ promptID: UUID, sessionID: String, threadID: String, turnID: String, revision: String
    ) throws -> RemotePrompt {
        guard let prompt = prompts[promptID] else { throw RemoteActionError.unknownPrompt }
        guard prompt.sessionID == sessionID, prompt.target.thread == threadID, prompt.turnID == turnID
        else { throw RemoteActionError.wrongScope }
        guard prompt.revision == revision else { throw RemoteActionError.staleRevision }
        return prompt
    }

    @discardableResult
    package mutating func claim(
        promptID: UUID, claimantID: String, sessionID: String, threadID: String, turnID: String,
        expectedRevision: String
    ) throws -> RemotePrompt {
        guard !claimantID.isBlank else { throw RemoteActionError.invalidPrompt }
        var prompt = try checked(
            promptID, sessionID: sessionID, threadID: threadID, turnID: turnID, revision: expectedRevision)
        guard prompt.actionable else { throw RemoteActionError.notPending }
        if let other = prompt.claimantID, other != claimantID { throw RemoteActionError.claimedByOther }
        prompt.state = .claimed
        prompt.claimantID = claimantID
        prompts[promptID] = prompt
        return prompt
    }

    package mutating func apply(
        _ request: RemoteActionRequest, at now: Date = Date()
    ) throws -> RemoteActionResult {
        guard !request.claimantID.isBlank else { throw RemoteActionError.invalidPrompt }
        var prompt = try checked(
            request.promptID, sessionID: request.sessionID, threadID: request.threadID, turnID: request.turnID,
            revision: request.expectedRevision)
        if let previous = prompts.values.first(where: { $0.operationID == request.id }) {
            guard previous.id == prompt.id,
                previous.decisionFingerprint == (try request.decision.fingerprint(claimant: request.claimantID))
            else { throw RemoteActionError.unknownOperation }
            return .duplicate(receipt(for: previous))
        }
        guard prompt.actionable else {
            if prompt.claimantID != request.claimantID { prompt.decision = nil }
            return .alreadyResolved(receipt(for: prompt))
        }
        if let other = prompt.claimantID, other != request.claimantID { throw RemoteActionError.claimedByOther }
        guard prompt.allows(request.decision) else { throw RemoteActionError.invalidDecision }
        prompt.state = .committed
        prompt.claimantID = request.claimantID
        prompt.operationID = request.id
        prompt.decision = request.decision
        prompt.decisionFingerprint = try request.decision.fingerprint(claimant: request.claimantID)
        prompt.committedAt = now
        prompts[prompt.id] = prompt
        return .committed(receipt(for: prompt))
    }

    private func operation(_ id: UUID) throws -> RemotePrompt {
        guard let prompt = prompts.values.first(where: { $0.operationID == id }) else {
            throw RemoteActionError.unknownOperation
        }
        return prompt
    }

    @discardableResult
    package mutating func markDelivered(_ operationID: UUID, at now: Date = Date()) throws -> RemoteActionReceipt {
        var prompt = try operation(operationID)
        if prompt.deliveredAt == nil {
            prompt.deliveredAt = now
            if prompt.state == .committed {
                prompt.state = prompt.observedAt == nil ? .delivered : .observed
            }
            prompts[prompt.id] = prompt
        }
        return receipt(for: prompt)
    }

    /// A completed original turn is independent evidence. It can race the WebSocket send.
    /// It never proves which client won and cannot manufacture a transport receipt.
    @discardableResult
    package mutating func markObserved(_ operationID: UUID, at now: Date = Date()) throws -> RemoteActionReceipt {
        var prompt = try operation(operationID)
        if prompt.observedAt == nil, prompt.state == .committed || prompt.state == .delivered {
            prompt.observedAt = now
            if prompt.deliveredAt != nil { prompt.state = .observed }
            prompts[prompt.id] = prompt
        }
        return receipt(for: prompt)
    }

    /// serverRequest/resolved also fires on cleanup. Record that separately from continuation.
    @discardableResult
    package mutating func markExternallyResolved(
        promptID: UUID, sessionID: String, threadID: String, turnID: String, revision: String,
        source: RemoteResolutionSource, at now: Date = Date()
    ) throws -> RemoteActionReceipt {
        var prompt = try checked(promptID, sessionID: sessionID, threadID: threadID, turnID: turnID, revision: revision)
        if prompt.resolvedAt == nil {
            prompt.resolvedAt = now
            prompt.resolutionSource = source
        }
        if prompt.actionable || ((source == .cancelled || source == .failed) && prompt.observedAt == nil) {
            prompt.state = .resolved
            prompt.resolutionSource = source
        }
        prompts[prompt.id] = prompt
        return receipt(for: prompt)
    }

    package func receipt(operationID: UUID) throws -> RemoteActionReceipt {
        receipt(for: try operation(operationID))
    }

    private func receipt(for prompt: RemotePrompt) -> RemoteActionReceipt {
        RemoteActionReceipt(
            operationID: prompt.operationID, promptID: prompt.id, requestID: prompt.requestID,
            threadID: prompt.target.thread, turnID: prompt.turnID, itemID: prompt.itemID, sessionID: prompt.sessionID,
            state: prompt.state, decision: prompt.decision, committedAt: prompt.committedAt,
            deliveredAt: prompt.deliveredAt, resolvedAt: prompt.resolvedAt, observedAt: prompt.observedAt,
            resolutionSource: prompt.resolutionSource)
    }

    /// Only completed or attempted operations survive disconnection. A fresh App Server
    /// request must authorize a fresh claim. Keep no command, patch, answer or question text.
    package var checkpoint: Self {
        var result = Self()
        for var prompt in prompts.values where !prompt.actionable {
            prompt.title = ""
            prompt.body = ""
            prompt.questions = []
            prompt.allowedDecisions = []
            prompt.claimantID = nil
            prompt.decision = nil
            result.prompts[prompt.id] = prompt
        }
        return result
    }
}

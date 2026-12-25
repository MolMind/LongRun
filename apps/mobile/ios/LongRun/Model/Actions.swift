import Foundation

struct Question: Codable, Identifiable, Hashable {
    let id: String
    let text: String
    let options: [String]
    var descriptions: [String]?
    var allowsOther: Bool?
    var acceptsText: Bool { options.isEmpty || allowsOther == true }
    func description(of option: String) -> String? {
        guard let descriptions, let i = options.firstIndex(of: option), descriptions.indices.contains(i),
              !descriptions[i].trimmed.isEmpty else { return nil }
        return descriptions[i]
    }
}

enum Action: String, Codable, Identifiable {
    case answer, approve, reject, cancel, followUp, pause, resume
    var id: Self { self }
    var confirmation: SessionEventType {
        switch self {
        case .answer, .approve, .reject, .cancel: .requestResolved
        case .followUp: .turnStarted
        case .pause: .paused
        case .resume: .resumed
        }
    }

    var title: String {
        switch self {
        case .answer: "回答"
        case .approve: "批准"
        case .reject: "拒绝"
        case .cancel: "取消操作"
        case .followUp: "发送追问"
        case .pause: "暂停会话"
        case .resume: "继续会话"
        }
    }
}

struct Prompt: Codable, Hashable, Identifiable {
    static let maxAnswerBytes = 16_384
    enum Kind: String, Codable { case question, approval, followUp, pause, resume }

    let requestId: String
    let turnId: String
    let revision: Int
    let kind: Kind
    let text: String
    let questions: [Question]
    let actions: [Action]
    let expiresAt: Date
    let scopes: [Scope]
    var id: String { requestId }
    var scope: Scope { kind == .question || kind == .approval ? .decisions : .controls }

    func validate() throws {
        guard requestId.isWireID, turnId.isWireID, revision > 0, !text.trimmed.isEmpty, text.utf8.count <= 4096,
            !actions.isEmpty, actions.uniqueIDs, scopes.uniqueIDs,
            questions.count <= 12, questions.uniqueIDs, (kind == .question) == !questions.isEmpty
        else { throw ClientError.invalidSnapshot }
        switch kind {
        case .question:
            guard actions == [.answer],
                questions.allSatisfy({ q in
                    q.id.isWireID && !q.text.trimmed.isEmpty && q.text.utf8.count <= 4096
                        && q.options.count <= 16 && q.options.allSatisfy(\.isLabel)
                        && Set(q.options).count == q.options.count
                        && (q.descriptions.map { $0.count == q.options.count && $0.allSatisfy { $0.utf8.count <= 4096 } } ?? true)
                })
            else { throw ClientError.invalidSnapshot }
        case .approval:
            guard Set(actions).isSubset(of: [.approve, .reject, .cancel]) else { throw ClientError.invalidSnapshot }
        case .followUp, .pause, .resume:
            guard actions.count == 1, actions.first?.rawValue == kind.rawValue else {
                throw ClientError.invalidSnapshot
            }
        }
    }

    /// Never convert an approval or a missing structured answer into a new turn.
    func normalized(_ input: AnswerInput) throws -> NormalizedAnswer {
        guard let action = input.action, actions.contains(action) else { throw ClientError.invalidAnswer }
        switch kind {
        case .question:
            guard input.answers.count == questions.count, input.message.isEmpty else { throw ClientError.invalidAnswer }
            let values = try questions.map { question in
                guard let value = input.answers[question.id], !value.trimmed.isEmpty,
                    value.utf8.count <= Prompt.maxAnswerBytes,
                    question.acceptsText || question.options.contains(value)
                else { throw ClientError.invalidAnswer }
                return QuestionAnswer(questionId: question.id, value: question.options.contains(value) ? value : value.trimmed)
            }
            return NormalizedAnswer(answers: values)
        case .followUp:
            guard input.answers.isEmpty, !input.message.trimmed.isEmpty,
                input.message.utf8.count <= Prompt.maxAnswerBytes
            else { throw ClientError.invalidAnswer }
            return NormalizedAnswer(message: input.message.trimmed)
        case .approval, .pause, .resume:
            guard input.message.isEmpty, input.answers.isEmpty else { throw ClientError.invalidAnswer }
            return NormalizedAnswer()
        }
    }
}

struct AnswerInput: Equatable {
    var action: Action?
    var answers: [String: String] = [:]
    var message = ""
}

/// Retain only typed text, never an action, an approval, or a selected option.
struct TextDraft: Codable, Equatable {
    let key: SessionKey
    let promptDigest: String
    let fields: [String: String]
    let message: String

    init?(key: SessionKey, prompt: Prompt, input: AnswerInput) {
        guard let digest = try? Wire.encode(prompt).digest else { return nil }
        let fields = input.answers.filter { key, value in
            !value.isEmpty && value.utf8.count <= Prompt.maxAnswerBytes
                && prompt.questions.contains { $0.id == key && $0.acceptsText && !$0.options.contains(value) }
        }
        let message = prompt.kind == .followUp && input.message.utf8.count <= Prompt.maxAnswerBytes ? input.message : ""
        guard !fields.isEmpty || !message.isEmpty else { return nil }
        self.key = key
        self.promptDigest = digest
        self.fields = fields
        self.message = message
    }

    func matches(_ key: SessionKey, _ prompt: Prompt) -> Bool {
        self.key == key && (try? Wire.encode(prompt).digest) == promptDigest
    }
}

struct QuestionAnswer: Codable, Equatable {
    let questionId: String
    let value: String
}

struct NormalizedAnswer: Codable, Equatable {
    var answers: [QuestionAnswer]?
    var message: String?
}

/// Captured when the user opens the editor. Rechecked against the current projection on submit.
struct Ticket: Hashable {
    let key: SessionKey
    let pairingId: String
    let generation: Int
    let snapshotVersion: Int
    let sourceRevision: Int
    let prompt: Prompt

    /// Keep the current choice and keyboard when another session changes the device snapshot.
    /// A new pairing, connection, request or source revision always gets a fresh editor.
    struct EditorID: Hashable {
        let key: SessionKey
        let pairingId: String
        let generation: Int
        let sourceRevision: Int
        let prompt: Prompt
    }

    var editorID: EditorID {
        EditorID(key: key, pairingId: pairingId, generation: generation, sourceRevision: sourceRevision, prompt: prompt)
    }
}

struct Submission: Codable {
    let operationId: String
    let pairingId: String
    let pairingVersion: Int
    let revocationVersion: Int
    let sourceDeviceId: String
    let targetDeviceId: String
    let codexInstanceId: String
    let sessionId: String
    let turnId: String
    let requestId: String
    let expectedRevision: Int
    let action: Action
    let normalizedAnswer: NormalizedAnswer
    let clientUserMessageId: String?
    let clientSnapshotVersion: Int
    let clientConnectionGeneration: Int
}

enum ReceiptState: String, Codable, CaseIterable {
    case submitted, relayed, hostReceived, validated, codexAccepted, observed
    case expired, stale, rejected, revoked, offline, conflict, unknown

    var inFlight: Bool { [.submitted, .relayed, .hostReceived, .validated, .codexAccepted].contains(self) }
    func canAdvance(to next: ReceiptState) -> Bool {
        guard inFlight else { return false }
        let path: [ReceiptState] = [.submitted, .relayed, .hostReceived, .validated, .codexAccepted, .observed]
        guard let current = path.firstIndex(of: self) else { return false }
        guard let later = path.firstIndex(of: next) else { return true }
        return later == current + 1
    }

    var title: String {
        switch self {
        case .submitted: "已提交，等待 Mac 核对"
        case .relayed: "已转发，等待 Mac 接收"
        case .hostReceived: "Mac 已收到"
        case .validated: "Mac 已核对"
        case .codexAccepted: "Codex 已接受，等待会话更新"
        case .observed: "已处理"
        case .expired: "请求已过期"
        case .stale: "请求已更新，请重新查看会话"
        case .rejected: "请求被拒绝"
        case .revoked: "授权已撤销"
        case .offline: "来源 Mac 离线"
        case .conflict: "请求冲突，请重新查看会话"
        case .unknown: "结果待核实，请重新查看会话"
        }
    }
}

struct Evidence: Codable, Equatable {
    let eventId: String
    let eventType: SessionEventType
    let operationId: String
    let turnId: String
    let requestId: String
    let sourceRevision: Int
}

struct Receipt: Codable {
    let operationId: String
    let sourceDeviceId: String
    let codexInstanceId: String
    let sessionId: String
    let turnId: String
    let requestId: String
    let receiptVersion: Int
    let state: ReceiptState
    let observedEvidence: Evidence?
    let updatedAt: Date
    var errorCode: String?
}

/// Only correlation fields are persisted. There is no executable queue or saved answer.
struct Operation: Codable, Equatable {
    let id: String
    let key: SessionKey
    let requestId: String
    let turnId: String
    let revision: Int
    let sourceRevision: Int
    let expectedEvent: SessionEventType
    let startedAt: Date
    var state: ReceiptState = .submitted
    var version = 0
    var eventEvidence: Evidence?
    var pendingEvidence: Evidence?

    func matches(_ prompt: Prompt) -> Bool {
        requestId == prompt.requestId && turnId == prompt.turnId && revision == prompt.revision
    }

    mutating func receive(_ receipt: Receipt) throws {
        guard id == receipt.operationId, key.deviceId == receipt.sourceDeviceId,
            key.codexInstanceId == receipt.codexInstanceId, key.sessionId == receipt.sessionId,
            requestId == receipt.requestId, turnId == receipt.turnId
        else { throw ClientError.invalidFrame }
        guard state.inFlight, receipt.receiptVersion > version else { return }
        guard receipt.receiptVersion == version + 1, state.canAdvance(to: receipt.state),
            (receipt.state == .observed) == (receipt.observedEvidence != nil)
        else { throw ClientError.stale }
        if let proof = receipt.observedEvidence {
            guard proof.operationId == id, proof.turnId == turnId, proof.requestId == requestId,
                proof.eventType == expectedEvent,
                proof.sourceRevision > sourceRevision, proof.eventId.isWireID
            else { throw ClientError.invalidFrame }
            pendingEvidence = proof
        } else {
            state = receipt.state
        }
        version = receipt.receiptVersion
        try reconcile()
    }

    mutating func record(_ event: SessionEvent) throws {
        guard state.inFlight, event.operationId == id else { return }
        guard event.key == key, event.turnId == turnId, event.requestId == requestId,
            event.eventType == expectedEvent, expectedEvent.permits(event.session.state),
            event.session.state != .failed, event.session.state != .unknown,
            event.session.sourceRevision > sourceRevision, !event.session.prompts.contains(where: matches)
        else { throw ClientError.stale }
        eventEvidence = Evidence(
            eventId: event.eventId, eventType: event.eventType, operationId: id, turnId: turnId,
            requestId: requestId, sourceRevision: event.session.sourceRevision)
        try reconcile()
    }

    private mutating func reconcile() throws {
        guard let eventEvidence, let pendingEvidence else { return }
        guard eventEvidence == pendingEvidence else { throw ClientError.invalidFrame }
        state = .observed
    }
}

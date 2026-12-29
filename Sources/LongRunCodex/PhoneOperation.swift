import Foundation
import CryptoKit
import LongRunCore

package enum PhoneOperationError: String, Error { case expired, stale, rejected, conflict, unknown, revoked, offline }

/// A phone submits the identifiers and answers it was shown. The host supplies
/// all RPC identifiers, command metadata, target paths and session settings.
package struct PhoneOperation: Decodable {
    package enum Action: String, Decodable {
        case approve, reject, cancel, answer, pause, resume, followUp
        package var event: String {
            switch self {
            case .approve, .reject, .cancel, .answer: "requestResolved"
            case .pause: "paused"
            case .resume: "resumed"
            case .followUp: "turnStarted"
            }
        }
        var scope: String { event == "requestResolved" ? "decision.submit" : "session.control" }
    }
    package struct Answer: Decodable {
        package struct Field: Decodable {
            let questionId: String
            let value: String
        }
        let answers: [Field]?
        let message: String?
    }
    package let operationId: String
    package let pairingId: String
    package let pairingVersion: Int
    package let revocationVersion: Int
    package let sourceDeviceId: String
    package let targetDeviceId: String
    package let codexInstanceId: String
    package let sessionId: String
    package let turnId: String
    package let requestId: String
    package let expectedRevision: Int
    package let clientConnectionGeneration: Int
    package let clientSnapshotVersion: Int
    package let clientUserMessageId: String?
    package let action: Action
    package let normalizedAnswer: Answer

    package static func parse(_ request: PhoneRequest, hostID: String) throws -> Self {
        let op = try JSONDecoder().decode(Self.self, from: PhoneLink.json(request.payload))
        guard request.kind == "decision.submit", request.scopes.contains(op.action.scope),
              op.pairingId == request.route.id, op.pairingVersion == request.route.version,
              op.revocationVersion == request.route.revocationVersion, op.sourceDeviceId == request.phoneID,
              op.targetDeviceId == hostID, op.clientConnectionGeneration == request.generation,
              op.clientSnapshotVersion > 0, op.clientSnapshotVersion <= request.snapshotVersion,
              UUID(uuidString: op.operationId) != nil, UUID(uuidString: op.codexInstanceId) != nil,
              op.expectedRevision > 0 else { throw PhoneOperationError.stale }
        return op
    }

    package func decision(for prompt: RemotePrompt) throws -> RemoteDecision {
        guard clientUserMessageId == nil, normalizedAnswer.message == nil,
              prompt.turnID == turnId, prompt.target.id == sessionId else { throw PhoneOperationError.rejected }
        if action == .answer {
            guard prompt.kind == .question, let values = normalizedAnswer.answers,
                values.count == prompt.questions.count else { throw PhoneOperationError.rejected }
            var answers = [String: [String]]()
            for answer in values {
                guard let question = prompt.questions.first(where: { $0.id == answer.questionId }),
                    answers[answer.questionId] == nil, answer.value.utf8.count <= 16_384,
                    !answer.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    question.isOther || question.options.contains(where: { $0.label == answer.value })
                else { throw PhoneOperationError.rejected }
                answers[answer.questionId] = [answer.value]
            }
            return .answers(answers)
        }
        guard normalizedAnswer.answers == nil, prompt.kind != .question else { throw PhoneOperationError.rejected }
        let choice: RemoteDecision
        switch action {
        case .approve: choice = .approve
        case .reject: choice = .reject
        case .cancel: choice = .cancel
        default: throw PhoneOperationError.rejected
        }
        guard prompt.allowedDecisions.contains(choice) else { throw PhoneOperationError.rejected }
        return choice
    }

    package func control() throws -> (client: UUID, text: String)? {
        guard normalizedAnswer.answers == nil else { throw PhoneOperationError.rejected }
        switch action {
        case .pause, .resume:
            guard normalizedAnswer.message == nil, clientUserMessageId == nil else { throw PhoneOperationError.rejected }
            if action == .pause { return nil }
            return (UUID(), "请从刚才中断的位置继续原任务，先核对已完成的操作，避免重复执行。")
        case .followUp:
            guard let value = normalizedAnswer.message, value.utf8.count <= 16_384,
                !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let id = clientUserMessageId, let client = UUID(uuidString: id) else {
                throw PhoneOperationError.rejected
            }
            return (client, value)
        default: throw PhoneOperationError.rejected
        }
    }

    package var correlation: JSON {
        ["operationId": operationId, "codexInstanceId": codexInstanceId, "sessionId": sessionId,
         "turnId": turnId, "requestId": requestId]
    }

    package func receipt(_ state: String, version: Int, evidence: JSON? = nil) -> JSON {
        var body = correlation
        body["sourceDeviceId"] = targetDeviceId
        body["receiptVersion"] = version
        body["state"] = state
        body["observedEvidence"] = evidence
        body["updatedAt"] = ISO8601DateFormatter().string(from: Date())
        return body
    }

    package func event(session: JSON, base: Int) throws -> (message: JSON, evidence: JSON) {
        guard let state = session["state"] as? String else { throw PhoneOperationError.unknown }
        switch action {
        case .pause: guard state == "paused" else { throw PhoneOperationError.unknown }
        case .resume, .followUp: guard state == "running" else { throw PhoneOperationError.unknown }
        default: guard !["unknown", "failed"].contains(state) else { throw PhoneOperationError.unknown }
        }
        guard let revision = session["sourceRevision"] as? Int, session["sessionId"] as? String == sessionId,
              revision > clientSnapshotVersion, base > 0, base < Int.max else { throw PhoneOperationError.unknown }
        let eventID = UUID().uuidString
        var message = correlation
        message["deviceId"] = targetDeviceId
        message["baseSnapshotVersion"] = base
        message["nextSnapshotVersion"] = base + 1
        message["session"] = session
        message["lastSyncedAt"] = ISO8601DateFormatter().string(from: Date())
        message["eventId"] = eventID
        message["eventType"] = action.event
        let evidence: JSON = ["eventId": eventID, "eventType": action.event, "sourceRevision": revision,
                              "operationId": operationId, "turnId": turnId, "requestId": requestId]
        return (message, evidence)
    }
}

/// A stable ticket for one exact App Server request or one observed turn state.
package struct PhoneOffer {
    package enum Kind: String { case question, approval, followUp, pause, resume }
    package let kind: Kind
    package let turn: String
    package let prompt: RemotePrompt?
    package let id: String
    package let revision: Int
    package let expires: Date

    package init(kind: Kind, turn: String, prompt: RemotePrompt?, stableID: String? = nil) {
        self.kind = kind
        self.turn = turn
        self.prompt = prompt
        if let prompt {
            self.id = Self.remoteRequestID(prompt.requestID)
            self.revision = Self.promptRevision(prompt)
        } else if let stableID {
            self.id = stableID
            self.revision = Self.stableRevision(stableID, turn: turn)
        } else {
            self.id = UUID().uuidString
            self.revision = Int(Date().timeIntervalSince1970 * 1_000)
        }
        self.expires = Date().addingTimeInterval(1800)
    }

    package static func remoteRequestID(_ id: RemoteRequestID) -> String {
        switch id { case .integer(let value): return String(value); case .string(let value): return value }
    }

    package static func stableRevision(_ id: String, turn: String) -> Int {
        let digest = Data(SHA256.hash(data: Data((id + "\n" + turn).utf8)))
        let raw = digest.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Int(raw & 0x3fff_ffff_ffff_ffff) + 1
    }

    package static func promptRevision(_ prompt: RemotePrompt) -> Int {
        let digest = Data(SHA256.hash(data: Data((prompt.sessionID + "/" + prompt.id.uuidString + "/" + prompt.revision).utf8)))
        let raw = digest.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return Int(raw & 0x3fff_ffff_ffff_ffff) + 1
    }

    package static func validID(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 128 && text.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 58, 95].contains($0)
        }
    }

    package var payload: JSON? {
        guard Self.validID(id), Self.validID(turn) else { return nil }
        var text: String
        var actions = [kind.rawValue]
        var questions: [JSON] = []
        switch kind {
        case .question:
            guard let prompt, (1...12).contains(prompt.questions.count) else { return nil }
            text = prompt.questions.count == 1 ? prompt.questions[0].question : "请回答以下问题"
            actions = ["answer"]
            for field in prompt.questions {
                guard Self.validID(field.id), field.question.utf8.count <= 4096, field.options.count <= 16,
                    field.options.allSatisfy({ $0.label.utf8.count <= 512 && $0.label.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil })
                else { return nil }
                var item: JSON = ["id": field.id, "text": field.question, "options": field.options.map(\.label)]
                if field.isOther && !field.options.isEmpty { item["allowsOther"] = true }
                if !field.options.isEmpty { item["descriptions"] = field.options.map(\.description) }
                questions.append(item)
            }
        case .approval:
            guard let prompt else { return nil }
            text = prompt.title + (prompt.body.isEmpty ? "" : "\n" + prompt.body)
            actions = prompt.allowedDecisions.compactMap {
                switch $0 {
                case .approve: "approve"
                case .cancel: "cancel"
                case .reject: "reject"
                case .answers: nil
                }
            }
        case .pause: text = "暂停会话"
        case .resume: text = "继续会话"
        case .followUp: text = "追问"
        }
        guard !actions.isEmpty, Set(actions).count == actions.count, text.utf8.count <= 4096,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return ["requestId": id, "turnId": turn, "revision": revision, "kind": kind.rawValue, "text": text,
                "actions": actions, "questions": questions, "scopes": [prompt == nil ? "session.control" : "decision.submit"],
                "expiresAt": ISO8601DateFormatter().string(from: expires)]
    }

    package func validate(_ op: PhoneOperation) throws {
        guard Date() < expires else { throw PhoneOperationError.expired }
        guard op.requestId == id, op.expectedRevision == revision, op.turnId == turn,
              (payload?["actions"] as? [String])?.contains(op.action.rawValue) == true else { throw PhoneOperationError.stale }
        if let prompt { _ = try op.decision(for: prompt) } else { _ = try op.control() }
    }
}

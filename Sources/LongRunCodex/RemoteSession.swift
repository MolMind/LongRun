import Foundation
import LongRunCore

/// One connection generation owns a single verified thread. Only requests actually
/// received on this generation can be answered. Checkpoints carry no write authority.
@MainActor final class RemoteSession {
    enum Event {
        case prompt(RemotePrompt)
        case receipt(RemoteActionReceipt)
        case ephemeralReply(String, String)
    }

    private struct Item: Hashable {
        let turn: String
        let id: String
    }

    let sessionID: String
    let target: Target
    let scope: RemoteScope
    private(set) var activeTurn: String?
    let url: URL
    private let lease: FileLease
    private let generation = UUID()
    private var previews = [Item: String]()
    private var ended = Set<String>()
    private var cleared = Set<RemoteRequestID>()
    private(set) var ledger: RemotePromptLedger
    private(set) var failed = false
    var ready = false

    init(sessionID: String, target: Target, scope: RemoteScope) throws {
        guard (scope.managed || target.environment != .daily), target.identified,
            !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw CodexIssue.ownership }
        self.sessionID = sessionID
        self.target = target
        self.scope = scope
        url = try PrivateFiles.directory(scope.directory, createIfMissing: false).appending(
            path: "remote-\(target.id).json")
        lease = try FileLease(url.appendingPathExtension("lock"))
        ledger = try PrivateFiles.read(RemotePromptLedger.self, from: url) ?? RemotePromptLedger()
        guard ledger == ledger.checkpoint,
            ledger.prompts.allSatisfy({ id, p in p.id == id && p.sessionID == sessionID && p.target == target }),
            Set(ledger.prompts.values.map(\.requestID)).count == ledger.prompts.count
        else { throw CodexIssue.ownership }
    }

    private func save(_ draft: RemotePromptLedger) throws {
        guard !failed else { throw StorageError.write }
        do {
            let data = try JSONEncoder().encode(draft.checkpoint)
            guard data.count <= 16 * 1024 * 1024 else { throw StorageError.write }
            try PrivateFiles.write(data, to: url)
            ledger = draft
        } catch {
            // Even a failing sync may have already replaced the file. Require a clean reload.
            failed = true
            throw error
        }
    }

    func claim(
        promptID: UUID, claimantID: String, sessionID: String, threadID: String, turnID: String,
        expectedRevision: String
    ) throws -> RemotePrompt {
        guard ready, !failed else { throw CodexIssue.ownership }
        return try ledger.claim(
            promptID: promptID, claimantID: claimantID, sessionID: sessionID, threadID: threadID,
            turnID: turnID, expectedRevision: expectedRevision)
    }

    /// Validate retries before any new RPC, including a retry while the original send is suspended.
    func preview(_ request: RemoteActionRequest) throws -> RemoteActionResult {
        guard ready, !failed else { throw CodexIssue.ownership }
        var draft = ledger
        return try draft.apply(request)
    }

    func commit(_ request: RemoteActionRequest) throws -> RemoteActionResult {
        guard ready, !failed else { throw CodexIssue.ownership }
        var draft = ledger
        let result = try draft.apply(request)
        if case .committed = result { try save(draft) }
        return result
    }

    func delivered(_ id: UUID) throws -> RemoteActionReceipt {
        var draft = ledger
        let receipt = try draft.markDelivered(id)
        try save(draft)
        return receipt
    }

    private func resolve(_ p: RemotePrompt, _ source: RemoteResolutionSource) throws -> [Event] {
        var draft = ledger
        let receipt = try draft.markExternallyResolved(
            promptID: p.id, sessionID: sessionID, threadID: target.thread, turnID: p.turnID, revision: p.revision,
            source: source)
        guard draft != ledger else { return [] }
        try save(draft)
        return [.receipt(receipt)]
    }

    /// Only a terminal observation of this exact turn reconciles an offline receipt.
    func terminal(turn: String, status: String) throws -> [Event] {
        guard ["completed", "failed", "interrupted"].contains(status) else { return [] }
        ended.insert(turn)
        if activeTurn == turn { activeTurn = nil }
        previews = previews.filter { $0.key.turn != turn }
        var events = [Event]()
        for p in ledger.prompts.values where p.turnID == turn && p.state != .observed && p.state != .resolved {
            if let id = p.operationID, status == "completed" {
                var draft = ledger
                let receipt = try draft.markObserved(id)
                if draft != ledger {
                    try save(draft)
                    events.append(.receipt(receipt))
                }
            } else {
                let source: RemoteResolutionSource =
                    switch status {
                    case "completed": .codex
                    case "failed": .failed
                    default: .cancelled
                    }
                events += try resolve(p, source)
            }
        }
        return events
    }

    func receive(method: String, id: Any?, params: JSON) throws -> [Event] {
        guard !failed, params["threadId"] as? String == target.thread else { return [] }
        switch method {
        case "turn/started":
            guard id == nil, let turn = params["turn"] as? JSON, let key = turn["id"] as? String,
                !ended.contains(key)
            else { return [] }
            activeTurn = key
            var events = [Event]()
            for p in ledger.pending where p.turnID != key {
                events += try resolve(p, .cancelled)
            }
            return events
        case "item/completed":
            guard scope.ephemeral, id == nil, let turn = params["turnId"] as? String, turn == activeTurn,
                let item = params["item"] as? JSON, item["type"] as? String == "agentMessage",
                let text = item["text"] as? String
            else { return [] }
            return [.ephemeralReply(turn, text)]
        case "serverRequest/resolved":
            guard id == nil, let requestID = RemoteWire.identifier(params["requestId"]) else { return [] }
            cleared.insert(requestID)
            guard let p = ledger.prompts.values.first(where: { $0.requestID == requestID })
            else { return [] }
            return try resolve(p, .codex)
        case "turn/completed":
            guard id == nil, let turn = params["turn"] as? JSON, let key = turn["id"] as? String,
                let status = turn["status"] as? String
            else { return [] }
            return try terminal(turn: key, status: status)
        case "item/started", "item/fileChange/patchUpdated":
            guard id == nil, let turn = params["turnId"] as? String, !ended.contains(turn) else { return [] }
            let item = params["item"] as? JSON
            guard method == "item/fileChange/patchUpdated" || item?["type"] as? String == "fileChange",
                let itemID = (item?["id"] ?? params["itemId"]) as? String
            else { return [] }
            let key = Item(turn: turn, id: itemID)
            let preview = RemoteWire.filePreview(item?["changes"] ?? params["changes"], workspace: scope.workspace)
            guard previews[key] != preview else { return [] }
            previews[key] = preview
            var events = [Event]()
            for p in ledger.pending where p.turnID == turn && p.itemID == itemID && p.kind == .fileApproval {
                events += try resolve(p, .cancelled)
            }
            return events
        case "item/tool/requestUserInput", "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
            guard let requestID = RemoteWire.identifier(id), !cleared.contains(requestID),
                let turn = params["turnId"] as? String,
                let item = params["itemId"] as? String, !ended.contains(turn), !scope.ephemeral || activeTurn == turn,
                let prompt = try RemoteWire.prompt(
                    method: method, id: requestID, params: params, sessionID: sessionID, target: target,
                    generation: generation, filePreview: previews[Item(turn: turn, id: item)],
                    mayApprove: scope.mayApprove)
            else { return [] }
            let stored = try ledger.register(prompt)
            return stored.id == prompt.id ? [.prompt(stored)] : []
        default: return []
        }
    }
}

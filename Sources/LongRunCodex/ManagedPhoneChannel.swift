import Foundation
import LongRunCore

/// Resolved exclusively from the Mac journal. A remote message can only select an
/// existing entry, never supply a thread, workspace, socket or account to connect to.
package struct PhoneGuard: Equatable {
    package let target: Target
    package let poolID: UUID
    package let instance: UUID
    package let profileID: UUID
    package let owner: String
    package let guardGrant: UUID
    package let recordGrant: UUID

    package static func resolve(_ id: String, book: Book, watch: WatchState) -> Self? {
        guard let record = watch.records[id], record.target.id == id, record.target.identified,
              let poolID = record.poolID, let pool = book.pool(poolID), pool.mode == .codex,
              let binding = watch.guards[poolID], !binding.isMonitor, binding.poolID == poolID,
              binding.environmentID == pool.environmentID, binding.environment == record.target.environment,
              binding.host == record.target.host, binding.account == record.target.account,
              let member = book.members(poolID).first(where: { $0.id == binding.accountID }),
              member.source == nil, !member.needsLogin, member.account == binding.account,
              !member.owner.isEmpty, record.failure == nil else { return nil }
        switch record.status {
        case .running, .approval, .answer, .cancelled, .resting, .completed, .ended:
            guard let turn = record.observedTurn, PhoneOffer.validID(turn) else { return nil }
            if record.status != .approval && record.status != .answer {
                guard watch.phoneControlAvailable(record.target, turn: turn, interrupt: record.status == .running) else { return nil }
            }
        default: return nil
        }
        switch binding.environment {
        case .daily: guard binding.host == PrivateFiles.fingerprint("local", member.owner) else { return nil }
        case .isolated(let id): guard member.id == id else { return nil }
        }
        return Self(target: record.target, poolID: poolID, instance: pool.environmentID, profileID: member.id,
                    owner: member.owner, guardGrant: binding.authorization, recordGrant: record.authorization)
    }

    package var sessionKey: String {
        PrivateFiles.fingerprint("phone-session", target.id, guardGrant.uuidString, recordGrant.uuidString)
    }

    package func control(for record: GuardRecord) -> PhoneOffer? {
        guard record.target == target, record.authorization == recordGrant,
              let turn = record.observedTurn, PhoneOffer.validID(turn) else { return nil }
        let kind: PhoneOffer.Kind
        switch record.status {
        case .running: kind = .pause
        case .cancelled: kind = .resume
        case .resting, .completed, .ended: kind = .followUp
        default: return nil
        }
        return PhoneOffer(kind: kind, turn: turn, prompt: nil,
                          stableID: PrivateFiles.fingerprint(sessionKey, kind.rawValue, turn))
    }

    @MainActor package func endpoint() throws -> Endpoint {
        switch target.environment {
        case .daily:
            guard let endpoint = Desktop.mainEndpoint() else { throw CodexIssue.mainControl }
            return endpoint
        case .isolated(let id):
            guard id == profileID, let endpoint = Desktop.running(id), !endpoint.isNative,
                endpoint.instance.uuidString == target.host, endpoint.poolID == poolID,
                endpoint.environmentID == instance else { throw CodexIssue.ownership }
            return endpoint
        }
    }
}

/// A secondary connection to an already running, LongRun-owned Codex endpoint.
/// It never creates a profile or launches, restarts, focuses or closes the desktop.
@MainActor package final class ManagedPhoneChannel: CodexChannel, RemoteServerOwner {
    package let binding: PhoneGuard
    package let endpoint: Endpoint
    private var scope: RemoteScope?

    package init(binding: PhoneGuard) throws {
        self.binding = binding
        endpoint = try binding.endpoint()
        try super.init(endpoint: endpoint)
    }

    package func connect() async throws {
        let target = binding.target
        switch target.environment {
        case .daily:
            let home = endpoint.codexHome.map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex")
            try await initialize(home: home, store: nil)
        case .isolated(let id):
            let profile = try ProfileHome(id: id, createIfMissing: false).runtime(for: endpoint)
            try await initialize(home: profile.home, store: profile.store)
        }
        let user = try await identity()
        guard user.owner == binding.owner else { throw CodexIssue.identity }
        let account: String
        if let workspace = user.workspace { account = PrivateFiles.fingerprint(workspace) }
        else { account = try await readLimits(for: user).account }
        guard account == target.account else { throw CodexIssue.identity }
        let result = try await request("thread/read", ["threadId": target.thread, "includeTurns": false])
        guard let row = result["thread"] as? JSON, ThreadDecoder.matches(row, target: target),
              row["modelProvider"] as? String == "openai", let path = row["cwd"] as? String, path.hasPrefix("/"),
              try binding.endpoint() == endpoint, try await identity() == user else { throw CodexIssue.ownership }
        let root = try PrivateFiles.directory(PrivateFiles.root.appending(path: "PhoneLedgers"))
        let instance = try PrivateFiles.directory(root.appending(path: endpoint.instance.uuidString))
        let directory = try PrivateFiles.directory(instance.appending(path: binding.sessionKey))
        scope = RemoteScope(directory: directory, workspace: URL(fileURLWithPath: path, isDirectory: true),
                            source: .managed(user, account))
    }

    func remoteScope(for target: Target) throws -> RemoteScope {
        guard let scope, target == binding.target, try binding.endpoint() == endpoint,
            PrivateFiles.fingerprint(scope.workspace.path) == target.workspace else { throw CodexIssue.ownership }
        return scope
    }
}

package extension ManagedPhoneChannel {
    private func exactThread(_ expectedTurn: String) async throws -> (JSON, JSON) {
        let info = try await request("thread/read", ["threadId": binding.target.thread, "includeTurns": false])
        guard let row = info["thread"] as? JSON, ThreadDecoder.matches(row, target: binding.target),
              let status = row["status"] as? JSON, status["type"] as? String != nil else {
            throw CodexIssue.ownership
        }
        let page = try await request("thread/turns/list", [
            "threadId": binding.target.thread, "limit": 1, "itemsView": "notLoaded",
            "sortDirection": "desc", "deferImages": true,
        ])
        guard let turn = (page["data"] as? [JSON])?.first, turn["id"] as? String == expectedTurn else {
            throw CodexIssue.mainChanged
        }
        return (row, turn)
    }

    private func checkBeforeWrite(_ validate: () throws -> Void) async throws {
        let target = binding.target
        guard let scope, case .managed(let user, let expected) = scope.source,
              try await identity() == user, expected == target.account,
              (try await request("thread/queue/list", ["threadId": target.thread, "limit": 1])["data"] as? [Any])?.isEmpty == true,
              try binding.endpoint() == endpoint else { throw CodexIssue.mainChanged }
        try Task.checkCancellation()
        try validate()
    }

    func interrupt(turn: String, validate: () throws -> Void) async throws {
        let (row, last) = try await exactThread(turn)
        guard (row["status"] as? JSON)?["type"] as? String == "active",
              ((row["status"] as? JSON)?["activeFlags"] as? [String])?.isEmpty == true,
              last["status"] as? String == "inProgress" else { throw CodexIssue.mainChanged }
        try await checkBeforeWrite(validate)
        _ = try await request("turn/interrupt", ["threadId": binding.target.thread, "turnId": turn])
        for _ in 0..<60 {
            let (_, current) = try await exactThread(turn)
            if current["status"] as? String == "interrupted" { return }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw CodexIssue.timeout
    }

    func followUp(turn: String, text: String, client: UUID, validate: () throws -> Void,
                  beforeStart: () throws -> Void) async throws -> String {
        let (row, last) = try await exactThread(turn)
        guard (row["status"] as? JSON)?["type"] as? String == "idle",
              ["completed", "failed", "interrupted"].contains(last["status"] as? String),
              (try await request("thread/queue/list", ["threadId": binding.target.thread, "limit": 1])["data"] as? [Any])?.isEmpty == true
        else { throw CodexIssue.mainChanged }
        try validate()
        let joined = try await request("thread/resume", ["threadId": binding.target.thread, "excludeTurns": true])
        guard (joined["thread"] as? JSON)?["id"] as? String == binding.target.thread else { throw CodexIssue.mainChanged }
        let (current, latest) = try await exactThread(turn)
        guard (current["status"] as? JSON)?["type"] as? String == "idle",
              latest["status"] as? String == last["status"] as? String else { throw CodexIssue.mainChanged }
        try await checkBeforeWrite(beforeStart)
        let reply = try await request("turn/start", [
            "threadId": binding.target.thread, "clientUserMessageId": client.uuidString,
            "input": [["type": "text", "text": text]],
        ])
        guard let next = reply["turn"] as? JSON, let id = next["id"] as? String,
              id != turn, next["status"] as? String == "inProgress" else { throw CodexIssue.mainChanged }
        return id
    }
}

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
              let binding = watch.guards[poolID], binding.poolID == poolID,
              binding.environmentID == pool.environmentID, binding.environment == record.target.environment,
              binding.host == record.target.host, binding.account == record.target.account,
              let member = book.members(poolID).first(where: { $0.id == binding.accountID }),
              member.source == nil, !member.needsLogin, member.account == binding.account,
              !member.owner.isEmpty, record.failure == nil else { return nil }
        switch record.status {
        case .waiting, .yielding, .verifying, .uncertain, .missingProof, .changed: return nil
        default: break
        }
        switch binding.environment {
        case .daily: guard binding.host == PrivateFiles.fingerprint("local", member.owner) else { return nil }
        case .isolated(let id): guard member.id == id else { return nil }
        }
        return Self(target: record.target, poolID: poolID, instance: pool.environmentID, profileID: member.id,
                    owner: member.owner, guardGrant: binding.authorization, recordGrant: record.authorization)
    }

    package static func resolve(thread: String, instance: UUID, book: Book, watch: WatchState) -> Self? {
        guard let record = watch.records.values.first(where: { $0.target.thread == thread }),
              let poolID = record.poolID, let pool = book.pool(poolID), pool.environmentID == instance else { return nil }
        return resolve(record.target.id, book: book, watch: watch)
    }

    @MainActor package func endpoint() throws -> Endpoint {
        switch target.environment {
        case .daily:
            guard let endpoint = Desktop.mainEndpoint() else { throw CodexIssue.mainControl }
            return endpoint
        case .isolated(let id):
            guard id == profileID, let endpoint = Desktop.running(id),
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
            let profile = try ProfileHome(id: id, createIfMissing: false)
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
        let directory = try PrivateFiles.directory(root.appending(path: endpoint.instance.uuidString))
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

    package func interrupt(turn: String) async throws {
        let (row, last) = try await exactThread(turn)
        guard (row["status"] as? JSON)?["type"] as? String == "active",
              last["status"] as? String == "inProgress" else { throw CodexIssue.mainChanged }
        _ = try await request("turn/interrupt", ["threadId": binding.target.thread, "turnId": turn])
        for _ in 0..<60 {
            let (_, current) = try await exactThread(turn)
            if current["status"] as? String == "interrupted" { return }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw CodexIssue.timeout
    }

    package func followUp(turn: String, text: String, client: UUID) async throws -> String {
        let (row, last) = try await exactThread(turn)
        guard (row["status"] as? JSON)?["type"] as? String == "idle",
              ["completed", "failed", "interrupted"].contains(last["status"] as? String),
              (try await request("thread/queue/list", ["threadId": binding.target.thread, "limit": 1])["data"] as? [Any])?.isEmpty == true
        else { throw CodexIssue.mainChanged }
        let joined = try await request("thread/resume", ["threadId": binding.target.thread, "excludeTurns": true])
        guard (joined["thread"] as? JSON)?["id"] as? String == binding.target.thread else { throw CodexIssue.mainChanged }
        let reply = try await request("turn/start", [
            "threadId": binding.target.thread, "clientUserMessageId": client.uuidString,
            "input": [["type": "text", "text": text]],
        ])
        guard let next = reply["turn"] as? JSON, let id = next["id"] as? String,
              id != turn, next["status"] as? String == "inProgress" else { throw CodexIssue.mainChanged }
        return id
    }

    package func resume(turn: String, client: UUID) async throws -> String {
        try await followUp(turn: turn,
            text: "请从刚才中断的位置继续原任务，先核对已完成的操作，避免重复执行。", client: client)
    }
}

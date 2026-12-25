import Foundation
import LongRunCore

/// A binding comes from the owner of the transport, never from a remote request.
@MainActor protocol RemoteServerOwner: AnyObject {
    func remoteScope(for target: Target) throws -> RemoteScope
}

struct RemoteScope: Equatable {
    enum Source: Equatable {
        case localFixture
        case managed(Identity, String)
        // Authenticated integration tests remain separate from the production endpoint.
        case ephemeral(Identity)
        case storedTest(Identity)
    }
    let directory: URL
    let workspace: URL
    let source: Source

    var provider: String { source == .localFixture ? "fixture" : "openai" }
    var ephemeral: Bool {
        if case .ephemeral = source { return true }
        return false
    }

    var managed: Bool {
        if case .managed = source { return true }
        return false
    }
    var mayApprove: Bool { source == .localFixture || managed }
}

extension CodexConnection: RemoteServerOwner {
    func remoteScope(for target: Target) throws -> RemoteScope {
        guard profile.test, profile.store == "file", endpoint.desktop == nil,
            target.environment == .isolated(profile.id), target.host == endpoint.instance.uuidString,
            target.account == "fixture", try Endpoint.current(profile) == endpoint
        else { throw CodexIssue.ownership }
        return RemoteScope(directory: profile.folder, workspace: profile.work, source: .localFixture)
    }
}

extension CodexChannel {
    func verifiedScope(_ target: Target) throws -> RemoteScope {
        if let live = self as? ManagedPhoneChannel {
            let scope = try live.remoteScope(for: target)
            guard scope.managed, target.identified else { throw CodexIssue.ownership }
            return scope
        }
        guard let owner = self as? any RemoteServerOwner, case .isolated = target.environment, target.identified
        else { throw CodexIssue.ownership }
        let scope = try owner.remoteScope(for: target)
        let directory = scope.directory.resolvingSymlinksInPath().path
        let workspace = scope.workspace.resolvingSymlinksInPath().path
        guard !scope.managed, directory.hasPrefix(URL.temporaryDirectory.resolvingSymlinksInPath().path + "/"),
            workspace.hasPrefix(directory + "/"), target.workspace == PrivateFiles.fingerprint(workspace)
        else { throw CodexIssue.ownership }
        return scope
    }

    func verifyRemoteAccount(_ scope: RemoteScope, writing: Bool = true) async throws {
        switch scope.source {
        case .managed(let expected, let account):
            guard self is ManagedPhoneChannel, try await identity() == expected else { throw CodexIssue.identity }
            if expected.workspace == nil, writing {
                guard try await readLimits(for: expected).account == account else { throw CodexIssue.identity }
            }
        case .localFixture:
            let result = try await request("account/read", ["refreshToken": false])
            guard result["account"] is NSNull else { throw CodexIssue.identity }
        case .ephemeral(let expected), .storedTest(let expected):
            guard try await identity() == expected else { throw CodexIssue.identity }
        }
    }

    @discardableResult
    func remoteThread(_ target: Target, scope: RemoteScope) async throws -> JSON {
        let info = try await request("thread/read", ["threadId": target.thread, "includeTurns": false])
        guard let thread = info["thread"] as? JSON, thread["id"] as? String == target.thread,
            !scope.managed || ThreadDecoder.matches(thread, target: target),
            thread["modelProvider"] as? String == scope.provider,
            thread["ephemeral"] as? Bool == scope.ephemeral, !scope.ephemeral || thread["path"] is NSNull,
            let cwd = thread["cwd"] as? String, cwd.hasPrefix("/"),
            URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path == scope.workspace.resolvingSymlinksInPath().path,
            let state = thread["status"] as? JSON, let type = state["type"] as? String, type != "notLoaded"
        else { throw CodexIssue.ownership }
        return state
    }

    func remoteTurnIsWaiting(promptID: UUID, session: RemoteSession) async throws -> Bool {
        let target = session.target
        let scope = try verifiedScope(target)
        guard scope == session.scope, let prompt = session.ledger.prompts[promptID], prompt.target == target
        else { throw CodexIssue.ownership }
        try await verifyRemoteAccount(scope)
        if !scope.ephemeral {
            let page = try await request(
                "thread/turns/list", ["threadId": target.thread, "limit": 1, "itemsView": "notLoaded", "sortDirection": "desc", "deferImages": true])
            guard let turn = (page["data"] as? [JSON])?.first, turn["id"] as? String == prompt.turnID,
                turn["status"] as? String == "inProgress"
            else { return false }
        }
        let state = try await remoteThread(target, scope: scope)
        let flag = prompt.kind == .question ? "waitingOnUserInput" : "waitingOnApproval"
        return (!scope.ephemeral || session.activeTurn == prompt.turnID)
            && state["type"] as? String == "active" && (state["activeFlags"] as? [String])?.contains(flag) == true
    }
}

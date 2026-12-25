import Foundation
import LongRunCore

/// No secrets, credentials, account tokens or shell arguments are accepted on this route.
/// A complete membership edit is applied to a copy and committed as one Book mutation.
package struct PhoneCatalog {
    package enum Result: Equatable {
        case refresh(Profile)
        case moved(UUID)
        case reordered
        case saved(UUID)
        case deleted(UUID)
    }

    package struct Locks {
        let guardedPools: Set<UUID>
        let apiPools: Set<UUID>
        let accounts: Set<UUID>

        package init(guardedPools: Set<UUID> = [], apiPools: Set<UUID> = [], accounts: Set<UUID> = []) {
            self.guardedPools = guardedPools
            self.apiPools = apiPools
            self.accounts = accounts
        }
    }

    private struct Edit: Decodable {
        let deviceId: String
        let pairingId: String
        let operationId: UUID
        let expectedVersion: Int
        let catalogVersion: Int
        let poolId: UUID?
        let accountId: UUID?
        let accountIds: [UUID]?
        let action: String?
        let name: String?
        let delete: Bool?
    }

    package static func apply(_ request: PhoneRequest, hostID: String, version: Int, locks: Locks,
                              to book: inout Book) throws -> Result {
        guard request.expiresAt > Date(), book.accounts.count <= 256, book.pools.count <= 128,
              let edit = try? JSONDecoder().decode(Edit.self, from: PhoneLink.json(request.payload)),
              edit.deviceId == hostID, edit.pairingId == request.route.id,
              edit.catalogVersion == version, edit.expectedVersion >= version,
              edit.expectedVersion <= request.snapshotVersion else { throw PoolIssue.outdated }
        let apiPools = locks.apiPools.union(book.pools.filter { $0.mode == .api }.map(\.id))
        func movable(_ account: Profile, to destination: UUID?) throws {
            guard account.poolID != destination else { return }
            if locks.accounts.contains(account.id) { throw PoolIssue.apiGuardConflict }
            if let old = account.poolID, apiPools.contains(old) { throw PoolIssue.activeService }
            if let destination, apiPools.contains(destination) { throw PoolIssue.activeService }
        }

        var draft = book
        let outcome: Result
        switch request.kind {
        case "catalog.update":
            guard request.scopes.contains("account.manage"), edit.delete == nil, edit.name == nil else { throw CodexIssue.rejected }
            switch edit.action {
            case "reorder":
                guard let ids = edit.accountIds, !ids.isEmpty, edit.accountId == ids.first, edit.poolId == nil else { throw CodexIssue.rejected }
                try draft.reorderAccounts(ids)
                outcome = .reordered
            case "refresh":
                guard let account = book.accounts.first(where: { $0.id == edit.accountId }), edit.accountIds == nil else { throw CodexIssue.rejected }
                guard account.canRefreshQuota, edit.poolId == nil else { throw CodexIssue.rejected }
                return .refresh(account)
            case "move":
                guard let account = book.accounts.first(where: { $0.id == edit.accountId }), edit.accountIds == nil else { throw CodexIssue.rejected }
                guard request.scopes.contains("pool.manage") else { throw CodexIssue.rejected }
                try movable(account, to: edit.poolId)
                try draft.move(account.id, to: edit.poolId)
                outcome = .moved(account.id)
            default: throw CodexIssue.rejected
            }
        case "pool.update":
            guard request.scopes.contains("pool.manage"), edit.accountId == nil, edit.action == nil,
                  let members = edit.accountIds, Set(members).count == members.count,
                  Set(members).isSubset(of: Set(book.accounts.map(\.id))), let name = edit.name else {
                throw PoolIssue.unknown
            }
            if edit.delete == true {
                guard let id = edit.poolId, book.pool(id)?.name == name, members.isEmpty else { throw PoolIssue.outdated }
                guard !locks.guardedPools.contains(id) else { throw PoolIssue.apiGuardConflict }
                guard !apiPools.contains(id) else { throw PoolIssue.activeService }
                for member in book.members(id) { try movable(member, to: nil) }
                try draft.delete(id)
                outcome = .deleted(id)
            } else {
                let id: UUID
                if let target = edit.poolId {
                    try draft.rename(target, to: name)
                    id = target
                } else {
                    guard book.pools.count < 128 else { throw PoolIssue.invalidName }
                    id = try draft.create(name: name).id
                }
                let selected = Set(members)
                for account in book.accounts where account.poolID == id || selected.contains(account.id) {
                    let destination = selected.contains(account.id) ? id : nil
                    try movable(account, to: destination)
                    try draft.move(account.id, to: destination)
                }
                outcome = .saved(id)
            }
        default: throw CodexIssue.rejected
        }
        book = draft
        return outcome
    }

    package static func failure(_ error: Error) -> String {
        if let issue = error as? PoolIssue { return issue.message }
        if error is StorageError { return "Mac 正忙或无法保存，请稍后重试。" }
        return "操作未完成，请核对 Mac 的登录状态、网络和权限。"
    }
}

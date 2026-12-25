import Foundation

/// Version 2 archives still need the original field for older clients.
/// New code exposes this as the pool's operating mode.
private enum ArchiveKind: String, Codable {
    case task, api
}

package enum PoolMode: String, Codable, Equatable, Sendable {
    case codex
    case api
}

package struct ResourcePool: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    package var name: String
    /// Stable logical environment owned by this pool. The environment is
    /// created with the pool and is kept when accounts move in or out.
    package var environmentID: UUID
    package var mode: PoolMode

    package init(
        id: UUID = UUID(), name: String, environmentID: UUID? = nil, mode: PoolMode = .codex
    ) {
        self.id = id
        self.name = name
        self.environmentID = environmentID ?? id
        self.mode = mode
    }

    private enum CodingKeys: String, CodingKey { case id, name, environmentID, mode, kind }

    package init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        id = try data.decode(UUID.self, forKey: .id)
        name = try data.decode(String.self, forKey: .name)
        environmentID = try data.decodeIfPresent(UUID.self, forKey: .environmentID) ?? id
        if let value = try data.decodeIfPresent(PoolMode.self, forKey: .mode) {
            mode = value
        } else {
            mode = (try data.decodeIfPresent(ArchiveKind.self, forKey: .kind)) == .api ? .api : .codex
        }
    }

    package func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode(id, forKey: .id)
        try data.encode(name, forKey: .name)
        try data.encode(environmentID, forKey: .environmentID)
        try data.encode(mode, forKey: .mode)
        // Keep the legacy key for archives opened by older LongRun builds.
        try data.encode(mode == .api ? ArchiveKind.api : .task, forKey: .kind)
    }
}

package enum PoolIssue: Error, Equatable {
    case invalidName, duplicateName, unknown, outdated, activeService, apiGuardConflict, apiNeedsAccount, unavailableAccounts
    package var message: String {
        switch self {
        case .invalidName: "请输入 1 至 32 个字符的名称。"
        case .duplicateName: "已有同名资源池，请换个名称。"
        case .unknown: "账号或资源池已不存在。"
        case .outdated: "账号归属已变更，未重复移动。"
        case .activeService: "请先关闭该池的 API 模式。"
        case .apiGuardConflict: "请先停止该池的守护。"
        case .apiNeedsAccount: "本机 API 池至少需要一个账号。"
        case .unavailableAccounts: "该资源池暂无可用于守护的账号。"
        }
    }
}

/// A reversible change to one association only. Quota samples and login state
/// may have changed in the meantime and must never be restored by undo.
package struct Assignment: Equatable, Sendable {
    package let accountID: UUID
    package let from: UUID?
    package let to: UUID?
}

package struct Book: Codable, Equatable, Sendable {
    package var accounts: [Profile] = []
    package var withdrawnCockpit: [Profile] = []
    package private(set) var pools: [ResourcePool] = []
    // Read and round-trip the legacy field for downgrade compatibility only.
    package var secondWarningAccepted = false
    package var pending: UUID?
    package var pendingKey = false

    package init() {}

    private enum CodingKeys: String, CodingKey { case accounts, withdrawnCockpit, pools, secondWarningAccepted, pending, pendingKey, version }
    private enum LegacyKeys: String, CodingKey { case accounts, group, api }
    private struct LegacyAccount: Decodable {
        let id: UUID
        let inCollection: Bool
    }

    package init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        accounts = try data.decode([Profile].self, forKey: .accounts)
        withdrawnCockpit = try data.decodeIfPresent([Profile].self, forKey: .withdrawnCockpit) ?? []
        secondWarningAccepted = try data.decodeIfPresent(Bool.self, forKey: .secondWarningAccepted) ?? false
        pending = try data.decodeIfPresent(UUID.self, forKey: .pending)
        pendingKey = try data.decodeIfPresent(Bool.self, forKey: .pendingKey) ?? false
        if let version = try data.decodeIfPresent(Int.self, forKey: .version) {
            guard version == 2 else { throw StorageError.invalid }
            pools = try data.decode([ResourcePool].self, forKey: .pools)
        } else {
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            let taskName = try legacy.decode(String.self, forKey: .group)
            let apiName = try legacy.decode(String.self, forKey: .api)
            let memberships = try legacy.decode([LegacyAccount].self, forKey: .accounts)
            let task = try create(name: taskName)
            let other = (try? uniqueName(apiName)) ?? (String(apiName.prefix(26)) + " · API")
            _ = try create(name: other)
            pools[pools.count - 1].mode = .api
            let members = Set(memberships.filter(\.inCollection).map(\.id))
            for i in accounts.indices {
                accounts[i].poolID = members.contains(accounts[i].id) ? task.id : nil
            }
        }
        try validate()
    }

    package func encode(to encoder: Encoder) throws {
        try validate()
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode(2, forKey: .version)
        try data.encode(pools, forKey: .pools)
        try data.encode(accounts, forKey: .accounts)
        if !withdrawnCockpit.isEmpty { try data.encode(withdrawnCockpit, forKey: .withdrawnCockpit) }
        try data.encode(secondWarningAccepted, forKey: .secondWarningAccepted)
        try data.encodeIfPresent(pending, forKey: .pending)
        if pendingKey { try data.encode(true, forKey: .pendingKey) }
    }

    private func validate() throws {
        let ids = Set(accounts.map(\.id))
        let poolIDs = Set(pools.map(\.id))
        let environmentIDs = Set(pools.map(\.environmentID))
        guard !pendingKey || pending != nil, ids.count == accounts.count, pending.map({ !ids.contains($0) }) ?? true,
            poolIDs.count == pools.count,
            environmentIDs.count == pools.count,
            accounts.allSatisfy({ $0.poolID.map(poolIDs.contains) ?? true })
        else { throw StorageError.invalid }
        for item in pools {
            guard try uniqueName(item.name, excluding: item.id) == item.name else { throw StorageError.invalid }
        }
    }

    package func pool(_ id: UUID?) -> ResourcePool? { pools.first { $0.id == id } }
    package func members(_ id: UUID?) -> [Profile] { accounts.filter { $0.poolID == id } }

    package func uniqueName(_ raw: String, excluding id: UUID? = nil) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...32).contains(value.count), !value.contains(where: \.isNewline),
            value.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw PoolIssue.invalidName }
        guard
            !pools.contains(where: {
                $0.id != id && $0.name.compare(value, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
            })
        else { throw PoolIssue.duplicateName }
        return value
    }

    @discardableResult
    package mutating func create(name: String) throws -> ResourcePool {
        let item = ResourcePool(name: try uniqueName(name))
        pools.append(item)
        return item
    }

    /// Ordering is purely visual. References to pools and account order are stable.
    package mutating func movePool(_ source: UUID, to destination: UUID) throws {
        guard let from = pools.firstIndex(where: { $0.id == source }),
            let to = pools.firstIndex(where: { $0.id == destination })
        else { throw PoolIssue.unknown }
        guard from != to else { return }
        let moving = pools.remove(at: from)
        pools.insert(moving, at: to)
    }

    package mutating func rename(_ id: UUID, to raw: String) throws {
        guard let index = pools.firstIndex(where: { $0.id == id }) else { throw PoolIssue.unknown }
        pools[index].name = try uniqueName(raw, excluding: id)
    }

    package mutating func delete(_ id: UUID) throws {
        guard let index = pools.firstIndex(where: { $0.id == id }) else { throw PoolIssue.unknown }
        for i in accounts.indices where accounts[i].poolID == id { accounts[i].poolID = nil }
        for i in withdrawnCockpit.indices where withdrawnCockpit[i].poolID == id { withdrawnCockpit[i].poolID = nil }
        pools.remove(at: index)
    }

    @discardableResult
    package mutating func move(_ account: UUID, to destination: UUID?) throws -> Assignment? {
        guard let i = accounts.firstIndex(where: { $0.id == account }) else { throw PoolIssue.unknown }
        if let destination {
            guard pools.contains(where: { $0.id == destination }) else { throw PoolIssue.unknown }
        }
        let original = accounts[i].poolID
        guard original != destination else { return nil }
        accounts[i].poolID = destination
        return Assignment(accountID: account, from: original, to: destination)
    }

    /// Account order is visual and independent from pool membership.
    package mutating func moveAccount(_ source: UUID, to destination: UUID) throws {
        guard let from = accounts.firstIndex(where: { $0.id == source }),
              let to = accounts.firstIndex(where: { $0.id == destination }) else { throw PoolIssue.unknown }
        let moving = accounts.remove(at: from)
        accounts.insert(moving, at: to)
    }

    package mutating func reorderAccounts(_ ids: [UUID]) throws {
        guard ids.count == accounts.count, Set(ids).count == ids.count,
            Set(ids) == Set(accounts.map(\.id)) else { throw PoolIssue.outdated }
        let byID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        accounts = ids.compactMap { byID[$0] }
    }

    package mutating func setMode(_ mode: PoolMode, for id: UUID) throws {
        guard let index = pools.firstIndex(where: { $0.id == id }) else { throw PoolIssue.unknown }
        pools[index].mode = mode
    }

    package func canUndo(_ edit: Assignment) -> Bool {
        accounts.contains { $0.id == edit.accountID && $0.poolID == edit.to }
            && (edit.from == nil || pool(edit.from) != nil)
    }

    package mutating func undo(_ edit: Assignment) throws {
        guard canUndo(edit) else { throw PoolIssue.outdated }
        try move(edit.accountID, to: edit.from)
    }
}

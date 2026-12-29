import Foundation

/// A LongRun identifier is opaque. Neither a display name nor a Codex RPC id is a routing key.
struct SessionKey: Codable, Hashable, Identifiable {
    let deviceId: String
    let codexInstanceId: String
    let sessionId: String

    var id: Self { self }
}

enum Scope: String, Codable, CaseIterable, Identifiable {
    case sessions = "session.read"
    case decisions = "decision.submit"
    case controls = "session.control"
    case accounts = "account.catalog"
    case pools = "pool.read"
    case editPools = "pool.manage"
    case editAccounts = "account.manage"

    var id: Self { self }
    var title: String {
        switch self {
        case .sessions: "查看守护会话"
        case .decisions: "回答问题与审批"
        case .controls: "追问、暂停与继续"
        case .accounts: "查看账号与额度"
        case .pools: "查看资源池"
        case .editPools: "管理资源池"
        case .editAccounts: "管理账号"
        }
    }
    static func valid(_ scopes: [Scope]) -> Bool {
        let set = Set(scopes)
        return set.count == scopes.count && set.contains(.sessions)
            && (!set.contains(.editAccounts) || set.contains(.accounts))
            && (!set.contains(.editPools) || set.contains(.pools))
            && (!set.contains(.pools) || set.contains(.accounts))
    }
}

enum SessionState: String, Codable {
    case unknown, idle, running, waitingForDecision, waitingForApproval, paused, quotaPaused, completed, failed

    var title: String {
        switch self {
        case .unknown: "状态待确认"
        case .idle: "空闲"
        case .running: "仍在执行"
        case .waitingForDecision: "等待你的决定"
        case .waitingForApproval: "等待审批"
        case .paused: "已暂停"
        case .quotaPaused: "额度暂停"
        case .completed: "本轮已结束"
        case .failed: "会话异常"
        }
    }
}

/// Results are a bounded projection from the host. No transcript, tool log, diff or terminal fields.
struct AgentResult: Codable, Equatable {
    enum Source: String, Codable { case harness }
    let source: Source
    let turnId: String
    let text: String
}

struct GuardSession: Codable, Identifiable, Equatable {
    let sessionId: String
    let title: String
    var state: SessionState
    var quota: Int?
    var sourceRevision: Int
    var goalStatus: String?
    var result: AgentResult?
    var pendingDecision: Prompt?
    var controls: [Prompt] = []

    var id: String { sessionId }
    var prompts: [Prompt] { pendingDecision.map { [$0] } ?? controls }

    func validate() throws {
        guard sessionId.isWireID, title.isLabel, quota.isPercent, sourceRevision > 0, goalStatus?.isLabel != false,
            result.map({ $0.turnId.isWireID && $0.text.utf8.count <= 16_384 }) ?? true,
            controls.count <= 3, Set(controls.map(\.kind)).count == controls.count,
            Set(controls.map(\.requestId)).count == controls.count
        else { throw ClientError.invalidSnapshot }
        if let pendingDecision {
            guard controls.isEmpty,
                (pendingDecision.kind == .question && state == .waitingForDecision)
                    || (pendingDecision.kind == .approval && state == .waitingForApproval)
            else { throw ClientError.invalidSnapshot }
        }
        for prompt in controls {
            switch (prompt.kind, state) {
            case (.followUp, .completed), (.followUp, .idle), (.pause, .running), (.resume, .paused): break
            default: throw ClientError.invalidSnapshot
            }
        }
        try prompts.forEach { try $0.validate() }
    }
}

struct CodexInstance: Codable, Identifiable, Equatable {
    let codexInstanceId: String
    let displayName: String
    var sessions: [GuardSession]
    var id: String { codexInstanceId }
}

struct CatalogAccount: Codable, Identifiable, Equatable {
    enum Authorization: String, Codable { case verified, required, unknown }
    let accountRecordId: String
    let displayName: String
    let planType: String
    var harness: String?
    var subscriptionUntil: Date?
    let localAuthorization: Authorization
    let quota: Int?
    var poolId: String?
    var fiveHour: Int?
    var weekly: Int?
    var fiveHourReset: Date?
    var weeklyReset: Date?
    var weeklyOnly: Bool?
    var quotaCheckedAt: Date?
    var canRefresh: Bool?
    var isMainAccount: Bool?
    var canSwitchMain: Bool?
    var showsShort: Bool { fiveHour != nil || weeklyOnly != true || weekly == nil }
    var id: String { accountRecordId }
}

struct Pool: Codable, Identifiable, Equatable {
    let poolId: String
    let name: String
    var id: String { poolId }
}

struct DeviceSnapshot: Codable, Equatable {
    let deviceId: String
    var snapshotVersion: Int
    var lastSyncedAt: Date
    var instances: [CodexInstance]
    var accounts: [CatalogAccount]
    var pools: [Pool]
    var appliedOperationId: String?
    var hostInfo: LinkDevice?
    var catalogVersion: Int?
    var catalogComplete: Bool?
    var supportsReorder: Bool?

    var sessionCount: Int { instances.reduce(0) { $0 + $1.sessions.count } }

    func session(_ key: SessionKey) -> GuardSession? {
        guard key.deviceId == deviceId else { return nil }
        return instances.first { $0.id == key.codexInstanceId }?.sessions.first { $0.id == key.sessionId }
    }

    func members(of pool: Pool) -> [CatalogAccount] {
        accounts.filter { $0.poolId == pool.id }
    }

    func poolQuota(_ pool: Pool) -> Int? {
        let readings = members(of: pool).compactMap { account -> Int? in
            guard account.planType != "API Key", account.localAuthorization == .verified else { return nil }
            return account.quota
        }
        guard !readings.isEmpty else { return nil }
        return Int((Double(readings.reduce(0, +)) / Double(readings.count)).rounded())
    }

    func validate(for binding: DeviceBinding, now: Date) throws {
        guard deviceId == binding.deviceId, snapshotVersion > 0, lastSyncedAt <= now.addingTimeInterval(30),
            instances.count <= 32, instances.uniqueIDs, sessionCount <= 500,
            accounts.count <= 256, accounts.uniqueIDs, pools.count <= 128, pools.uniqueIDs,
            binding.scopes.contains(.accounts) || accounts.isEmpty,
            binding.scopes.contains(.pools) || pools.isEmpty,
            appliedOperationId?.isWireID != false, hostInfo?.valid != false
        else { throw ClientError.invalidSnapshot }
        let poolIds = Set(pools.map(\.id))
        let main = accounts.filter { $0.isMainAccount == true }
        let choices = accounts.filter { $0.canSwitchMain == true }
        if !main.isEmpty || !choices.isEmpty {
            guard binding.management, [.controls, .editAccounts, .pools].allSatisfy(binding.scopes.contains),
                  main.count == 1, let poolID = main.first?.poolId,
                  choices.allSatisfy({ $0.poolId == poolID && $0.isMainAccount != true && $0.localAuthorization != .required })
            else { throw ClientError.invalidSnapshot }
        }
        guard pools.allSatisfy({ $0.id.isWireID && $0.name.isLabel }),
            accounts.allSatisfy({ account in
                account.id.isWireID && account.displayName.isLabel && account.planType.isLabel
                    && account.quota.isPercent && account.fiveHour.isPercent && account.weekly.isPercent
                    && (account.poolId.map(poolIds.contains) ?? true)
            })
        else { throw ClientError.invalidSnapshot }
        for instance in instances {
            guard instance.id.isWireID, instance.displayName.isLabel, instance.sessions.uniqueIDs
            else { throw ClientError.invalidSnapshot }
            try instance.sessions.forEach { try $0.validate() }
        }
    }
}

enum SessionEventType: String, Codable {
    case stateChanged, requestResolved, turnStarted, turnCompleted, paused, resumed

    func permits(_ state: SessionState) -> Bool {
        switch self {
        case .stateChanged: true
        case .requestResolved: state != .failed && state != .unknown
        case .turnCompleted: state == .completed
        case .turnStarted, .resumed: state == .running
        case .paused: state == .paused
        }
    }
}

struct SessionEvent: Codable {
    let eventId: String
    let eventType: SessionEventType
    let deviceId: String
    let codexInstanceId: String
    let sessionId: String
    let baseSnapshotVersion: Int
    let nextSnapshotVersion: Int
    let lastSyncedAt: Date
    let session: GuardSession
    var operationId: String?
    var turnId: String?
    var requestId: String?

    var key: SessionKey { .init(deviceId: deviceId, codexInstanceId: codexInstanceId, sessionId: sessionId) }

    func validate() throws {
        guard eventType.permits(session.state), eventId.isWireID, turnId?.isWireID != false,
            requestId?.isWireID != false, operationId?.isWireID != false,
            operationId == nil || (turnId != nil && requestId != nil && eventType != .stateChanged)
        else { throw ClientError.invalidFrame }
        try session.validate()
    }
}

extension Array where Element: Identifiable {
    var uniqueIDs: Bool { Set(map(\.id)).count == count }
}

extension String {
    var isWireID: Bool {
        !isEmpty && utf8.count <= 128
            && utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || [45, 46, 58, 95].contains($0)
            }
    }

    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var isLabel: Bool {
        !trimmed.isEmpty && utf8.count <= 512
            && rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}

private extension Optional where Wrapped == Int {
    var isPercent: Bool { map { (0...100).contains($0) } ?? true }
}

enum ClientError: Error, LocalizedError, Equatable {
    case invalidSnapshot, invalidFrame, invalidInvite, duplicate, expired, rejected, offline, stale, restricted
    case invalidAnswer, invalidPool, conflict, disconnected, storage, timedOut, revoked, unavailable
    case catalog(String)

    var errorDescription: String? {
        switch self {
        case .catalog(let reason): reason
        case .invalidSnapshot: "会话状态不完整，请重新同步"
        case .invalidFrame: "无法核验消息，请检查配对"
        case .invalidInvite: "请扫描 Mac 上的 LongRun 配对二维码"
        case .duplicate: "此 Mac 已配对"
        case .expired: "请求已过期，请在 Mac 上重新发起"
        case .rejected: "Mac 未批准这次请求"
        case .offline: "Mac 离线，仅可查看上次同步的内容"
        case .stale: "会话已更新，请重新核对"
        case .restricted: "当前仅可查看"
        case .invalidAnswer: "请按问题要求完成选择或输入"
        case .invalidPool: "请输入有效且不重复的资源池名称"
        case .conflict: "该请求已提交，请核对最新状态"
        case .disconnected: "无法连接中继，请检查网络和地址"
        case .storage: "无法读取或保存本机记录，请解锁后重试"
        case .timedOut: "等待超时，请核对 Mac 上的状态"
        case .revoked: "设备授权已撤销"
        case .unavailable: "无法打开相机。请在“设置”中允许 LongRun 使用相机，并确认设备支持扫码。"
        }
    }
}

import Foundation

struct DeviceBinding: Codable, Equatable, Identifiable {
    let tenantId: String
    let pairingId: String
    let pairingVersion: Int
    let revocationVersion: Int
    let deviceId: String
    let phoneDeviceId: String
    let displayName: String
    let relay: URL
    let devicePublicKey: String
    let agreementPublicKey: String
    let scopes: [Scope]
    var hostInfo: LinkDevice?
    var sealed: Bool?
    var management: Bool { (sealed == true && relay == InviteReference.productionRelay) || InviteReference.testHost(relay) }
    var id: String { pairingId }
}

enum LinkState: String {
    case offline, connecting, syncing, ready, resyncRequired, revoking

    var title: String {
        switch self {
        case .offline: "离线"
        case .connecting: "连接中"
        case .syncing: "正在同步"
        case .ready: "在线"
        case .resyncRequired: "等待重新同步"
        case .revoking: "正在撤销"
        }
    }
}

/// A single checkpoint per pairing. Runtime online state and capability grants never survive launch.
struct Checkpoint: Codable, Equatable {
    let binding: DeviceBinding
    var snapshot: DeviceSnapshot?
    var generation = 0
    var sequence = 0
    var operations: [Operation] = []
    var drafts: [TextDraft]?
}

struct CatalogReceipt: Codable, Equatable {
    let operationId: String
    let error: String
}

struct AccountEdit: Codable, Equatable {
    enum Action: String, Codable { case move, refresh, reorder, switchMain }
    let operationId: String
    let deviceId: String
    let pairingId: String
    let expectedVersion: Int
    let catalogVersion: Int
    let accountId: String
    let accountIds: [String]?
    let action: Action
    let poolId: String?

    func confirmed(by snapshot: DeviceSnapshot) -> Bool {
        guard snapshot.deviceId == deviceId, snapshot.appliedOperationId == operationId,
            snapshot.snapshotVersion > expectedVersion else { return false }

        guard let profile = snapshot.accounts.first(where: { $0.id == accountId }) else { return false }
        switch action {
        case .move: return profile.poolId == poolId
        case .switchMain:
            return profile.isMainAccount == true && profile.canSwitchMain != true &&
                snapshot.accounts.filter { $0.isMainAccount == true }.count == 1 &&
                (snapshot.catalogVersion ?? 0) > catalogVersion
        case .refresh: return profile.localAuthorization == .verified && profile.quotaCheckedAt != nil
        case .reorder: return snapshot.accounts.map(\.id) == accountIds && (snapshot.catalogVersion ?? 0) > catalogVersion
        }
    }
}

struct PoolEdit: Codable, Equatable {
    let operationId: String
    let deviceId: String
    let pairingId: String
    let expectedVersion: Int
    let poolId: String?
    let name: String
    let accountIds: [String]
    var catalogVersion: Int?
    var delete: Bool?

    func confirmed(by snapshot: DeviceSnapshot) -> Bool {
        guard deviceId == snapshot.deviceId, snapshot.appliedOperationId == operationId,
            snapshot.snapshotVersion > expectedVersion
        else { return false }
        if delete == true {
            guard let poolId else { return false }
            return !snapshot.pools.contains(where: { $0.id == poolId }) && !snapshot.accounts.contains(where: { $0.poolId == poolId })
        }
        let candidates = snapshot.pools.filter { pool in
            pool.name == name && (poolId == nil || poolId == pool.id)
        }
        guard candidates.count == 1, let pool = candidates.first else { return false }
        return snapshot.members(of: pool).map(\.id).sorted() == accountIds
    }
}

struct DeviceState: Identifiable, Equatable {
    var record: Checkpoint
    var link: LinkState = .offline
    var capabilities: [String] = []
    var freshUntil = Date.distantPast
    var pendingPool: PoolEdit?
    var pendingAccount: AccountEdit?
    var confirmedAccountOperationId: String?
    var catalogFailure: CatalogReceipt?
    var catalogBusy: Bool { pendingPool != nil || pendingAccount != nil }
    var confirmedPoolOperationId: String?
    var binding: DeviceBinding { record.binding }
    var id: String { binding.deviceId }
    var snapshot: DeviceSnapshot? { record.snapshot }
    var generation: Int { record.generation }
    var hostInfo: LinkDevice? { snapshot?.hostInfo ?? binding.hostInfo }
    var name: String { hostInfo?.name ?? binding.displayName }
    var sessionCount: Int { snapshot?.sessionCount ?? 0 }

    func ready(at now: Date) -> Bool {
        link == .ready && freshUntil > now && snapshot != nil
    }

    mutating func authenticate(generation: Int, capabilities: [String]) throws {
        guard generation > record.generation, capabilities.contains("snapshot.v1"),
            capabilities.contains("pairing-revoke.v1")
        else { throw ClientError.invalidFrame }
        failClosed(.syncing)
        record.generation = generation
        record.sequence = 0
        self.capabilities = capabilities
    }

    /// On a gap or transport loss keep only the last verified views. Never replay a decision.
    mutating func failClosed(_ next: LinkState) {
        link = next
        freshUntil = .distantPast
        pendingPool = nil
        confirmedPoolOperationId = nil
        pendingAccount = nil
        confirmedAccountOperationId = nil
        catalogFailure = nil
        for i in record.operations.indices where record.operations[i].state.inFlight {
            record.operations[i].state = .unknown
        }
    }

    mutating func replace(_ incoming: DeviceSnapshot, sequence: Int, validUntil: Date, now: Date) throws {
        try incoming.validate(for: binding, now: now)
        guard capabilities.contains("account.catalog.v1") || (incoming.accounts.isEmpty && incoming.pools.isEmpty)
        else { throw ClientError.invalidSnapshot }
        guard [.syncing, .resyncRequired, .ready].contains(link), validUntil > now,
            sequence > record.sequence, incoming.snapshotVersion >= snapshot?.snapshotVersion ?? 0
        else { throw ClientError.stale }
        if let current = snapshot, current.snapshotVersion == incoming.snapshotVersion {
            guard current.instances == incoming.instances, current.accounts == incoming.accounts,
                current.pools == incoming.pools
            else { throw ClientError.stale }
        }
        // A new device-wide snapshot must not reintroduce an older revision of an existing session.
        if let current = snapshot {
            guard incoming.lastSyncedAt >= current.lastSyncedAt else { throw ClientError.stale }
            for instance in incoming.instances {
                for session in instance.sessions {
                    let key = SessionKey(deviceId: id, codexInstanceId: instance.id, sessionId: session.id)
                    if let old = current.session(key) {
                        guard session.sourceRevision > old.sourceRevision || session == old else {
                            throw ClientError.stale
                        }
                    }
                }
            }
        }
        if let pendingPool, incoming.appliedOperationId == pendingPool.operationId {
            guard pendingPool.confirmed(by: incoming) else { throw ClientError.stale }
            confirmedPoolOperationId = pendingPool.operationId
            self.pendingPool = nil
        }
        if let pendingAccount, incoming.appliedOperationId == pendingAccount.operationId {
            guard pendingAccount.confirmed(by: incoming) else { throw ClientError.stale }
            confirmedAccountOperationId = pendingAccount.operationId
            self.pendingAccount = nil
        }
        record.snapshot = incoming
        record.sequence = sequence
        freshUntil = validUntil
        link = .ready
        pruneHistory()
    }

    mutating func apply(_ event: SessionEvent, sequence: Int, validUntil: Date, now: Date) throws {
        guard ready(at: now), sequence == record.sequence + 1, validUntil > now,
            var current = snapshot, event.deviceId == id, event.sessionId == event.session.id,
            current.snapshotVersion == event.baseSnapshotVersion, event.baseSnapshotVersion < Int.max,
            event.nextSnapshotVersion == event.baseSnapshotVersion + 1,
            let i = current.instances.firstIndex(where: { $0.id == event.codexInstanceId }),
            let j = current.instances[i].sessions.firstIndex(where: { $0.id == event.sessionId }),
            event.session.sourceRevision > current.instances[i].sessions[j].sourceRevision,
            event.lastSyncedAt >= current.lastSyncedAt, event.lastSyncedAt <= now.addingTimeInterval(30)
        else { throw ClientError.stale }
        try event.validate()
        current.instances[i].sessions[j] = event.session
        current.snapshotVersion = event.nextSnapshotVersion
        current.lastSyncedAt = event.lastSyncedAt
        current.appliedOperationId = nil
        if let index = record.operations.firstIndex(where: { $0.id == event.operationId }) {
            try record.operations[index].record(event)
        }
        record.snapshot = current
        record.sequence = sequence
        freshUntil = validUntil
        pruneHistory()
    }

    mutating func receive(_ receipt: Receipt, sequence: Int, validUntil: Date, now: Date) throws {
        guard ready(at: now), sequence == record.sequence + 1, validUntil > now,
            let index = record.operations.firstIndex(where: { $0.id == receipt.operationId }),
            receipt.updatedAt <= now.addingTimeInterval(30)
        else { throw ClientError.stale }
        try record.operations[index].receive(receipt)
        record.sequence = sequence
        freshUntil = validUntil
    }

    /// A live heartbeat is not evidence of an answer. A silent receipt stream cannot leave an
    /// operation in flight forever, and a timeout must never create a new submission.
    mutating func expireReceipts(at now: Date) -> Bool {
        var changed = false
        for index in record.operations.indices {
            let item = record.operations[index]
            if item.state.inFlight && now.timeIntervalSince(item.startedAt) >= 60 {
                record.operations[index].state = .unknown
                changed = true
            }
        }
        return changed
    }

    func ticket(for key: SessionKey, prompt: Prompt) -> Ticket? {
        guard let snapshot, let session = snapshot.session(key), session.prompts.contains(prompt) else { return nil }
        return Ticket(
            key: key, pairingId: binding.pairingId, generation: generation,
            snapshotVersion: snapshot.snapshotVersion, sourceRevision: session.sourceRevision, prompt: prompt)
    }

    func blocked(_ ticket: Ticket, now: Date) -> ClientError? {
        guard ready(at: now) else { return .offline }
        let request = ticket.prompt
        guard self.ticket(for: ticket.key, prompt: request) == ticket else { return .stale }
        guard request.expiresAt > now else { return .expired }
        guard binding.scopes.contains(request.scope), request.scopes.contains(request.scope),
            capabilities.contains("decision-receipt.v1")
        else { return .restricted }
        guard
            !record.operations.contains(where: {
                $0.key == ticket.key && ($0.state.inFlight || $0.matches(request))
            })
        else { return .conflict }
        return nil
    }

    mutating func prepare(_ ticket: Ticket, input: AnswerInput, now: Date) throws -> Submission {
        if let reason = blocked(ticket, now: now) { throw reason }
        guard let action = input.action else { throw ClientError.invalidAnswer }
        let request = ticket.prompt
        let answer = try request.normalized(input)
        let operation = Operation(
            id: UUID().uuidString, key: ticket.key, requestId: request.requestId,
            turnId: request.turnId, revision: request.revision,
            sourceRevision: ticket.sourceRevision, expectedEvent: action.confirmation, startedAt: now)
        record.drafts?.removeAll { $0.matches(ticket.key, request) }
        record.operations.append(operation)
        return Submission(
            operationId: operation.id, pairingId: binding.pairingId, pairingVersion: binding.pairingVersion,
            revocationVersion: binding.revocationVersion, sourceDeviceId: binding.phoneDeviceId, targetDeviceId: id,
            codexInstanceId: ticket.key.codexInstanceId, sessionId: ticket.key.sessionId, turnId: request.turnId,
            requestId: request.requestId, expectedRevision: request.revision, action: action, normalizedAnswer: answer,
            clientUserMessageId: action == .followUp ? UUID().uuidString : nil,
            clientSnapshotVersion: ticket.snapshotVersion, clientConnectionGeneration: generation)
    }

    func canEditPools(at now: Date) -> Bool {
        ready(at: now) && binding.scopes.contains(.editPools)
            && capabilities.contains("account.catalog.v1") && capabilities.contains("pool.manage.v1")
            && !catalogBusy && snapshot?.catalogComplete != false
    }

    func canEditAccounts(at now: Date) -> Bool {
        ready(at: now) && binding.management && binding.scopes.contains(.editAccounts)
            && capabilities.contains("account.manage.v1") && snapshot?.catalogComplete == true
            && snapshot?.catalogVersion != nil && !catalogBusy
    }

    mutating func prepareAccount(_ account: CatalogAccount, action: AccountEdit.Action, poolId: String?,
                                 version: Int, expectedGeneration: Int, now: Date) throws -> AccountEdit {
        guard canEditAccounts(at: now), let snapshot, snapshot.catalogVersion == version,
              generation == expectedGeneration, let current = snapshot.accounts.first(where: { $0.id == account.id }),
              current.poolId == account.poolId else { throw ClientError.stale }
        switch action {
        case .move:
            guard canEditPools(at: now), poolId != current.poolId,
                poolId == nil || snapshot.pools.contains(where: { $0.id == poolId }) else { throw ClientError.restricted }
        case .switchMain:
            guard poolId == nil, current.canSwitchMain == true, current.isMainAccount != true,
                  current.localAuthorization != .required, let pool = current.poolId,
                  binding.scopes.contains(.controls), binding.scopes.contains(.pools),
                  snapshot.accounts.contains(where: { $0.isMainAccount == true && $0.poolId == pool })
            else { throw ClientError.restricted }
        case .refresh:
            guard poolId == nil, current.canRefresh == true else { throw ClientError.restricted }
        case .reorder:
            throw ClientError.restricted
        }
        let edit = AccountEdit(operationId: UUID().uuidString, deviceId: id, pairingId: binding.id,
                               expectedVersion: snapshot.snapshotVersion, catalogVersion: version,
                               accountId: account.id, accountIds: nil, action: action, poolId: poolId)
        pendingAccount = edit
        confirmedAccountOperationId = nil
        catalogFailure = nil
        return edit
    }

    mutating func prepareReorder(_ accounts: [CatalogAccount], version: Int, expectedGeneration: Int, now: Date) throws -> AccountEdit {
        guard canEditAccounts(at: now), let snapshot, snapshot.catalogVersion == version,
            generation == expectedGeneration, let first = accounts.first, accounts.count == snapshot.accounts.count,
            Set(accounts.map(\.id)) == Set(snapshot.accounts.map(\.id)), snapshot.supportsReorder == true
        else { throw ClientError.stale }
        let edit = AccountEdit(operationId: UUID().uuidString, deviceId: id, pairingId: binding.id,
                               expectedVersion: snapshot.snapshotVersion, catalogVersion: version,
                               accountId: first.id, accountIds: accounts.map(\.id), action: .reorder, poolId: nil)
        pendingAccount = edit
        confirmedAccountOperationId = nil
        catalogFailure = nil
        return edit
    }

    mutating func preparePool(
        id poolId: String?, name: String, members: Set<String>,
        expectedVersion: Int, expectedGeneration: Int, now: Date, deleting: Bool = false
    ) throws -> PoolEdit {
        guard canEditPools(at: now) else { throw ClientError.restricted }
        guard let snapshot, snapshot.snapshotVersion == expectedVersion, expectedGeneration == generation,
            members.isSubset(of: Set(snapshot.accounts.map(\.id)))
        else { throw ClientError.stale }
        if let poolId {
            guard let current = snapshot.pools.first(where: { $0.id == poolId }),
                  !deleting || (members.isEmpty && current.name == name) else { throw ClientError.stale }
        } else if deleting || snapshot.pools.count >= 128 {
            throw ClientError.invalidPool
        }
        guard name.trimmed.isLabel, name.trimmed.count <= 32,
            !snapshot.pools.contains(where: {
                $0.id != poolId && $0.name.compare(name.trimmed, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
            }) else { throw ClientError.invalidPool }
        let edit = PoolEdit(
            operationId: UUID().uuidString, deviceId: id, pairingId: binding.pairingId,
            expectedVersion: expectedVersion, poolId: poolId, name: name.trimmed, accountIds: members.sorted(),
            catalogVersion: snapshot.catalogVersion, delete: deleting ? true : nil)
        catalogFailure = nil
        pendingPool = edit
        confirmedPoolOperationId = nil
        return edit
    }

    mutating func updateDraft(_ input: AnswerInput, ticket: Ticket, now: Date) {
        guard ticket.pairingId == binding.id, ticket.key.deviceId == id, ticket.prompt.expiresAt > now,
            ticket.prompt.kind == .question || ticket.prompt.kind == .followUp,
            snapshot?.session(ticket.key)?.prompts.contains(ticket.prompt) == true,
            binding.scopes.contains(ticket.prompt.scope), ticket.prompt.scopes.contains(ticket.prompt.scope),
            !record.operations.contains(where: { $0.key == ticket.key && $0.matches(ticket.prompt) })
        else { return }
        var saved = (record.drafts ?? []).filter { !$0.matches(ticket.key, ticket.prompt) }
        if let draft = TextDraft(key: ticket.key, prompt: ticket.prompt, input: input) {
            saved.append(draft)
        }
        record.drafts = saved.isEmpty ? nil : saved
    }

    private mutating func pruneHistory() {
        guard let snapshot else { return }
        record.drafts?.removeAll { draft in
            guard let session = snapshot.session(draft.key) else { return true }
            return !session.prompts.contains { $0.expiresAt > snapshot.lastSyncedAt && draft.matches(draft.key, $0) }
        }
        record.operations.removeAll { item in
            guard !item.state.inFlight else { return false }
            guard let session = snapshot.session(item.key) else { return true }
            return item.sourceRevision < session.sourceRevision && !session.prompts.contains(where: item.matches)
                && (item.eventEvidence?.sourceRevision ?? 0) < session.sourceRevision
        }
    }
}

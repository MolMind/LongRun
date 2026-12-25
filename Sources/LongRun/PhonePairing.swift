import Foundation
import LongRunCodex
import LongRunCore

extension PanelModel {
    private var grantsFile: URL { PrivateFiles.root.appending(path: "phone-grants.json") }

    var showingPairingCode: Bool {
        current == .pairing && pairingError == nil
    }

    // The dialog owns this task. Closing it or replacing the invitation cancels
    // the wait. Check wall time again after sleep or a system clock adjustment.
    func refreshWhenExpired(_ invitation: PairInvitation) async {
        while !Task.isCancelled, current == .pairing, pairingInvitation == invitation {
            let remaining = invitation.expiresAt.timeIntervalSinceNow
            if remaining <= 0, busy == nil {
                preparePairingForUI()
                return
            }
            do { try await Task.sleep(for: .seconds(remaining > 0 ? min(remaining, 15) : 0.25)) }
            catch { return }
        }
    }

    func openPairing() {
        guard current == .home, busy == nil else { return }
        push(.pairing)
        preparePairingForUI()
    }

    private func savedRelay() -> RelayConfiguration? {
        if let custom = RelayConfiguration.fromEnvironment() { return custom }
        guard let token = RelayConfiguration.savedBootstrapToken else { return nil }
        return try? .nas(bootstrapToken: token)
    }

    /// Normal launch never initiates SSH or opens Keychain for an unpaired installation.
    func restorePhoneConnections() {
        guard !demo, !snapshot, FileManager.default.fileExists(atPath: grantsFile.path),
            let config = savedRelay()
        else { return }
        do {
            let service = try phoneService(config)
            if service.hasGrants { maintainConnection(to: service) }
        } catch {
            flash("无法恢复手机配对，请打开侧边栏二维码查看。")
        }
    }

    private func pairingOperation(_ title: String, work: @escaping @MainActor () async throws -> Void) {
        perform(title) { [weak self] in
            do { try await work() } catch {
                guard let self, current == .pairing else { return }
                pairingInvitation = nil
                pairingImage = nil
                if let issue = error as? CodexIssue {
                    pairingError = issue.message
                } else if let network = error as? URLError {
                    pairingError = "无法连接 Relay（\(network.errorCode)）。请检查网络后重试。"
                } else if error is StorageError || error is DecodingError {
                    pairingError = "无法读写本机配对记录，请检查 LongRun 数据目录。"
                } else {
                    pairingError = "无法连接配对服务，请检查 Mac 网络和 NAS 连接。"
                }
            }
        }
    }

    func preparePairingForUI() {
        guard current == .pairing, busy == nil else { return }
        pairingImage = nil
        pairingInvitation = nil
        guard !demo, !snapshot else { pairingError = "演示模式不能创建真实配对邀请。"; return }
        pairingError = nil
        pairingOperation("正在准备二维码") { [self] in
            let config: RelayConfiguration
            if let available = savedRelay() {
                config = available
            } else {
                config = try await RelayConfiguration.loadNASConfiguration()
                RelayConfiguration.saveBootstrapToken(config.bootstrapToken)
            }
            try Task.checkCancellation()
            guard current == .pairing else { return }
            let service = try phoneService(config)
            try await service.start()
            guard current == .pairing else { return }
            let invitation = try await service.createScanInvitation()
            guard current == .pairing else { return }
            let code = try service.code(for: invitation)
            guard let image = PairingQRCode.image(for: code, size: 244) else {
                pairingError = "未能生成二维码。"
                return
            }
            pairingImage = image
            pairingInvitation = invitation
            maintainConnection(to: service)
        }
    }

    private func phoneService(_ config: RelayConfiguration) throws -> MacPairingService {
        if let existing = pairingService, existing.configuration == config { return existing }
        let identity = try HostRelayIdentity.load()
        let service = MacPairingService(configuration: config, identity: identity)
        try service.restoreGrants(from: grantsFile)
        service.observePairing = { [weak self, weak service] request in
            Task { @MainActor in
                guard let self, let service, self.pairingService === service, self.current == .pairing,
                      self.pairingInvitation?.inviteId == request.inviteId, self.pairingImage != nil,
                      request.verifiedScan else {
                    try? await service?.reject(request)
                    return
                }
                self.pairingImage = nil
                self.pairingInvitation = nil
                do {
                    try await service.approve(request, scopes: request.requestedScopes)
                    self.maintainConnection(to: service)
                    if self.current == .pairing, self.pairingInvitation == nil {
                        self.home()
                        self.flash("已连接 " + request.displayName)
                    }
                } catch {
                    if self.current == .pairing, self.pairingInvitation == nil {
                        self.pairingError = "配对未完成，请重新扫码。"
                    }
                }
            }
        }
        service.devicesChanged = { [weak self, weak service] in
            guard let self, let service, self.pairingService === service else { return }
            self.pairedPhones = service.phones
        }
        service.handleAction = { [weak self, weak service] command in
            Task { @MainActor in
                guard let self, let service, self.pairingService === service, service.authorized(command) else { return }
                if command.kind == "catalog.update" || command.kind == "pool.update" {
                    await self.handleCatalog(command, service: service)
                } else if command.kind == "decision.submit" {
                    await self.handleRemoteAction(command, service: service)
                }
            }
        }
        service.provideSync = { [weak self] _ in self?.phoneSnapshot(hostID: identity.deviceId) }
        pairingService?.stop()
        pairingService = service
        pairedPhones = service.phones
        return service
    }

    func phoneSnapshot(hostID: String, forceAdvance: Bool = false) -> [String: Any] {
        let titles = Dictionary(conversations.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        return pairingProjection.snapshot(hostID: hostID, book: book, watch: journal.state, titles: titles, sessionDetails: remoteOffers, forceAdvance: forceAdvance)
    }

    private func handleCatalog(_ command: PhoneRequest, service: MacPairingService) async {
        guard let operation = command.payload["operationId"] as? String else { return }
        let hostID = service.identity.deviceId
        do {
            guard !demo, !snapshot, online, busy == nil, !syncingAccounts, service.authorized(command) else {
                throw StorageError.busy
            }
            _ = phoneSnapshot(hostID: hostID)
            let protected = Set(journal.state.guards.values.compactMap(\.accountID))
                .union(launchingAccountIDs).union(openingIsolatedIDs)
            let locks = PhoneCatalog.Locks(guardedPools: Set(book.pools.map(\.id).filter(guardedPool)),
                apiPools: activeAPIs, accounts: protected)
            let result = try commit {
                try PhoneCatalog.apply(command, hostID: hostID, version: pairingProjection.catalogVersion,
                                       locks: locks, to: &$0)
            }
            switch result {
            case .refresh(let account): try await readAccount(account)
            case .deleted(let id):
                services.removeValue(forKey: id)?.stop()
                if selectedPoolID == id { selectedPoolID = nil }
                if windowPoolID == id { windowPoolID = nil }
            case .saved, .moved, .reordered: break
            }
            didChange?()
            var payload = phoneSnapshot(hostID: hostID, forceAdvance: true)
            payload["appliedOperationId"] = operation
            try await service.reply(to: command, type: "session.snapshot", payload: payload)
        } catch {
            try? await service.reply(to: command, type: "catalog.receipt",
                payload: ["operationId": operation, "error": PhoneCatalog.failure(error)])
        }
        if service.hasSubscribers { await service.publishSnapshot(payload: phoneSnapshot(hostID: hostID)) }
    }

    private func handleRemoteAction(_ command: PhoneRequest, service: MacPairingService) async {
        let operationID = command.payload["operationId"] as? String ?? ""
        do {
            guard online, !demo, !snapshot, busy == nil, UUID(uuidString: operationID) != nil else { throw PhoneOperationError.stale }
            let op = try PhoneOperation.parse(command, hostID: service.identity.deviceId)
            guard let instance = UUID(uuidString: op.codexInstanceId),
                  let guardEntry = PhoneGuard.resolve(thread: op.sessionId, instance: instance,
                                                       book: book, watch: journal.state) else {
                throw PhoneOperationError.stale
            }
            let managed = try ManagedPhoneChannel(binding: guardEntry)
            defer { managed.close() }
            try await managed.connect()
            try await service.reply(to: command, type: "decision.receipt", payload: op.receipt("relayed", version: 1))
            try await service.reply(to: command, type: "decision.receipt", payload: op.receipt("hostReceived", version: 2))
            try await managed.configureRemoteManagement(sessionID: command.route.id, target: guardEntry.target)
            if let prompt = managed.remotePrompts.first(where: { Self.remoteRequestID($0.requestID) == op.requestId }) {
                let offer = PhoneOffer(kind: prompt.kind == RemotePromptKind.question ? PhoneOffer.Kind.question : PhoneOffer.Kind.approval,
                                       turn: prompt.turnID, prompt: prompt)
                try offer.validate(op)
                let decision = try op.decision(for: prompt)
                _ = try managed.claimRemotePrompt(promptID: prompt.id, claimantID: command.phoneID,
                    sessionID: command.route.id, threadID: guardEntry.target.thread,
                    turnID: prompt.turnID, expectedRevision: prompt.revision)
                try await service.reply(to: command, type: "decision.receipt", payload: op.receipt("validated", version: 3))
                let request = RemoteActionRequest(claimantID: command.phoneID, sessionID: command.route.id,
                    threadID: guardEntry.target.thread, turnID: prompt.turnID, promptID: prompt.id,
                    expectedRevision: prompt.revision, decision: decision)
                let result = try await managed.respondToRemote(request) { [weak self] in
                    guard let self, self.online, self.pairingService === service, service.authorized(command) else {
                        throw CodexIssue.ownership
                    }
                }
                guard case .committed = result else { throw PhoneOperationError.conflict }
                try await service.reply(to: command, type: "decision.receipt", payload: op.receipt("codexAccepted", version: 4))
                let evidence = try await self.refreshRemoteTarget(guardEntry, operation: op, command: command)
                try await service.reply(to: command, type: "session.event", payload: evidence.message)
                try await service.reply(to: command, type: "decision.receipt", payload: op.receipt("observed", version: 5, evidence: evidence.evidence))
                return
            }
            let controls = try op.control()
            switch op.action {
            case .pause:
                try await managed.interrupt(turn: op.turnId)
            case .followUp:
                guard let controls else { throw PhoneOperationError.rejected }
                _ = try await managed.followUp(turn: op.turnId, text: controls.text, client: controls.client)
            case .resume:
                _ = try await managed.resume(turn: op.turnId, client: controls?.client ?? UUID())
            default: throw PhoneOperationError.stale
            }
            try await service.reply(to: command, type: "decision.receipt", payload: op.receipt("validated", version: 3))
            try await service.reply(to: command, type: "decision.receipt", payload: op.receipt("codexAccepted", version: 4))
            let evidence = try await refreshRemoteTarget(guardEntry, operation: op, command: command)
            try await service.reply(to: command, type: "session.event", payload: evidence.message)
            try await service.reply(to: command, type: "decision.receipt", payload: op.receipt("observed", version: 5, evidence: evidence.evidence))
        } catch {
            let text = error is PhoneOperationError ? "请求已过期或会话已更新" : (error as? CodexIssue)?.message ?? "Mac 未接受此请求，请核对原会话。"
            try? await service.reply(to: command, type: "decision.receipt",
                                    payload: ["operationId": operationID, "sourceDeviceId": service.identity.deviceId,
                                              "codexInstanceId": command.payload["codexInstanceId"] as? String ?? "unknown",
                                              "sessionId": command.payload["sessionId"] as? String ?? "unknown",
                                              "turnId": command.payload["turnId"] as? String ?? "unknown",
                                              "requestId": command.payload["requestId"] as? String ?? "unknown",
                                              "receiptVersion": 1, "state": "rejected", "errorCode": text,
                                              "updatedAt": ISO8601DateFormatter().string(from: Date())])
        }
    }

    private static func remoteRequestID(_ id: RemoteRequestID) -> String {
        switch id { case .integer(let value): return String(value); case .string(let value): return value }
    }

    private func refreshRemoteTarget(_ entry: PhoneGuard, operation op: PhoneOperation, command: PhoneRequest) async throws -> (message: [String: Any], evidence: [String: Any]) {
        guard let profile = book.members(entry.poolID).first(where: { $0.id == entry.profileID }) else { throw PhoneOperationError.unknown }
        let endpoint = try entry.endpoint()
        let threads: [LiveThread]
        switch entry.target.environment {
        case .daily: threads = try await accounts.observeMain(profile, usage: journal.state.usageCursors)
        case .isolated: threads = try await accounts.observe(profile, receipts: [:], usage: journal.state.usageCursors,
                                                               tracked: [entry.target])
        }
        let daily: Bool
        if case .daily = entry.target.environment { daily = true } else { daily = false }
        try reconcile(threads, account: profile, instance: daily ? nil : endpoint.instance,
                      main: daily ? journal.state.guards[entry.poolID] : nil)
        let payload = phoneSnapshot(hostID: pairingService?.identity.deviceId ?? "", forceAdvance: false)
        guard let instance = (payload["instances"] as? [[String: Any]])?.first(where: { $0["codexInstanceId"] as? String == entry.instance.uuidString }),
              let session = (instance["sessions"] as? [[String: Any]])?.first(where: { $0["sessionId"] as? String == entry.target.thread }) else {
            throw PhoneOperationError.unknown
        }
        let base = pairingService?.lastSnapshot(for: command) ?? (payload["snapshotVersion"] as? Int ?? 1)
        var eventSession = session
        eventSession["sourceRevision"] = (session["sourceRevision"] as? Int ?? 0) + 1
        let eventID = UUID().uuidString
        let message: [String: Any] = ["eventId": eventID, "eventType": op.action.event, "deviceId": pairingService?.identity.deviceId ?? "",
            "codexInstanceId": entry.instance.uuidString, "sessionId": entry.target.thread, "baseSnapshotVersion": base,
            "nextSnapshotVersion": base + 1, "lastSyncedAt": ISO8601DateFormatter().string(from: Date()), "session": eventSession,
            "operationId": op.operationId, "turnId": op.turnId, "requestId": op.requestId]
        let evidence: [String: Any] = ["eventId": eventID, "eventType": op.action.event, "operationId": op.operationId,
            "turnId": op.turnId, "requestId": op.requestId, "sourceRevision": eventSession["sourceRevision"]!]
        return (message, evidence)
    }

    private func refreshRemoteOffers(_ service: MacPairingService) async {
        guard let phone = service.phones.first(where: { $0.managed && $0.connected }) else { return }
        var next = [String: [String: Any]]()
        for record in journal.state.records.values {
            guard let entry = PhoneGuard.resolve(record.target.id, book: book, watch: journal.state) else { continue }
            do {
                if [.approval, .answer].contains(record.status) {
                    let channel: ManagedPhoneChannel
                    if let current = remoteOfferChannels[record.target.id] { channel = current }
                    else {
                        channel = try ManagedPhoneChannel(binding: entry)
                        remoteOfferChannels[record.target.id] = channel
                        try await channel.connect()
                        try await channel.configureRemoteManagement(sessionID: phone.phoneID, target: entry.target)
                    }
                    guard let prompt = channel.remotePrompts.first else { continue }
                    let kind: PhoneOffer.Kind = prompt.kind == .question ? .question : .approval
                    let offer = PhoneOffer(kind: kind, turn: prompt.turnID, prompt: prompt)
                    if let payload = offer.payload { next[record.target.id] = ["pendingDecision": payload] }
                } else {
                    let kind: PhoneOffer.Kind?
                    switch record.status {
                    case .running: kind = .pause
                    case .cancelled: kind = .resume
                    case .resting, .completed, .ended: kind = .followUp
                    default: kind = nil
                    }
                    if let kind {
                        let offer = PhoneOffer(kind: kind, turn: record.target.thread, prompt: nil,
                                               stableID: PrivateFiles.fingerprint("phone-control", kind.rawValue, record.target.id))
                        if let payload = offer.payload { next[record.target.id] = ["controls": [payload]] }
                    }
                }
            } catch {
                remoteOfferChannels.removeValue(forKey: record.target.id)?.close()
            }
        }
        remoteOffers = next
    }

    private func maintainConnection(to service: MacPairingService) {
        pairingUpdates?.cancel()
        pairingUpdates = Task { [weak self, weak service] in
            while !Task.isCancelled {
                guard let self, let service, pairingService === service else { return }
                let inviting = current == .pairing && (pairingInvitation?.expiresAt ?? .distantPast) > .now
                guard inviting || service.hasGrants else { return }
                if online {
                    if !service.isConnected { try? await service.start() }
                    if service.hasSubscribers {
                        await refreshRemoteOffers(service)
                        await service.publishSnapshot(payload: phoneSnapshot(hostID: service.identity.deviceId))
                    }
                }
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
            }
        }
    }

    func disconnectPhone(_ id: String) {
        guard let service = pairingService, pairedPhones.contains(where: { $0.id == id }) else { return }
        Task {
            do {
                try await service.revokePhone(id)
            } catch {
                if error is StorageError { flash("无法保存断开记录，请检查本机存储。") }
                else { flash("已在本机停用，将在联网后完成断开。") }
            }
            if service.hasGrants { maintainConnection(to: service) }
        }
    }
}

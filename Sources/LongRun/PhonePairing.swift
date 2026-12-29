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
        let env = ProcessInfo.processInfo.environment
        if ["LONGRUN_RELAY_URL", "LONGRUN_RELAY_TENANT", "LONGRUN_RELAY_TOKEN", "LONGRUN_RELAY_API_URL"]
            .contains(where: { env[$0] != nil }) {
            return RelayConfiguration.fromEnvironment(env)
        }
        return .hosted()
    }

    /// Normal launch never opens Keychain for an unpaired installation.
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
                    pairingError = "无法连接配对服务，请检查 Mac 网络和服务器连接。"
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
            guard let config = savedRelay() else {
                pairingError = "请先配置配对服务器地址、租户和注册令牌，详见服务器部署说明。"
                return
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
        var details = [String: [String: Any]]()
        if online, busy == nil, !accounts.switchingInstance {
            for id in remoteOffers.keys {
                guard let (_, offer) = liveOffer(id), let payload = offer.payload else { continue }
                details[id] = offer.prompt == nil ? ["controls": [payload]] : ["pendingDecision": payload]
            }
        }
        return pairingProjection.snapshot(hostID: hostID, book: book, watch: journal.state, titles: titles,
                                          sessionDetails: details, main: phoneMain, forceAdvance: forceAdvance)
    }

    private func handleCatalog(_ command: PhoneRequest, service: MacPairingService) async {
        guard let operation = command.payload["operationId"] as? String else { return }
        let hostID = service.identity.deviceId
        do {
            guard !demo, !snapshot, online, busy == nil, !syncingAccounts, !accounts.switchingInstance, service.authorized(command) else {
                throw StorageError.busy
            }
            _ = phoneSnapshot(hostID: hostID)
            let protected = Set(journal.state.guards.values.compactMap(\.accountID))
                .union(launchingAccountIDs).union(openingIsolatedIDs).union(openAccountIDs)
            let locks = PhoneCatalog.Locks(guardedPools: Set(book.pools.map(\.id).filter(guardedPool)),
                apiPools: activeAPIs, accounts: protected, main: phoneMain)
            let result = try commit {
                try PhoneCatalog.apply(command, hostID: hostID, version: pairingProjection.catalogVersion,
                                       locks: locks, to: &$0)
            }
            switch result {
            case .refresh(let account): try await readAccount(account)
            case .switchMain(let account):
                try await switchFromPhone(account, command: command, service: service)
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

    private func liveOffer(_ id: String) -> (PhoneGuard, PhoneOffer)? {
        guard let (entry, offer) = remoteOffers[id], offer.expires > Date(),
              let record = journal.state.records[id], record.observedTurn == offer.turn,
              PhoneGuard.resolve(id, book: book, watch: journal.state) == entry,
              let endpoint = try? entry.endpoint() else { return nil }
        if let prompt = offer.prompt {
            guard record.status == (prompt.kind == .question ? .answer : .approval),
                  let channel = remoteOfferChannels[id], channel.binding == entry, channel.endpoint == endpoint,
                  channel.remotePrompts.contains(where: { $0.id == prompt.id && $0.revision == prompt.revision })
            else { return nil }
        } else if entry.control(for: record)?.id != offer.id { return nil }
        return (entry, offer)
    }

    private func handleRemoteAction(_ command: PhoneRequest, service: MacPairingService) async {
        guard let operationID = command.payload["operationId"] as? String, let uuid = UUID(uuidString: operationID) else { return }
        var version = 0
        var attempted = false
        do {
            let op = try PhoneOperation.parse(command, hostID: service.identity.deviceId)
            guard online, !demo, !snapshot, busy == nil, !accounts.switchingInstance,
                  let (entry, offer) = liveOffer(op.sessionId), entry.instance.uuidString == op.codexInstanceId
            else { throw PhoneOperationError.stale }
            try offer.validate(op)
            guard remoteOperations.insert(entry.poolID).inserted else { throw PhoneOperationError.conflict }
            defer { remoteOperations.remove(entry.poolID); pendingWake = true }
            let endpoint = try entry.endpoint()
            func receipt(_ state: String, evidence: [String: Any]? = nil) async throws {
                try await service.reply(to: command, type: "decision.receipt",
                    payload: op.receipt(state, version: version + 1, evidence: evidence))
                version += 1
            }
            func validate() throws {
                try Task.checkCancellation()
                guard online, busy == nil, !accounts.switchingInstance, pairingService === service,
                      service.authorized(command), try entry.endpoint() == endpoint,
                      PhoneGuard.resolve(op.sessionId, book: book, watch: journal.state) == entry,
                      journal.state.records[op.sessionId]?.observedTurn == op.turnId,
                      offer.expires > Date() else { throw PhoneOperationError.stale }
            }
            try await receipt("relayed")
            try await receipt("hostReceived")
            try validate()
            var expectedTurn = op.turnId
            if let prompt = offer.prompt {
                // Use the same connection that received the request. A second
                // connection cannot inherit either its lease or its reply rights.
                guard let managed = remoteOfferChannels[op.sessionId], managed.binding == entry, managed.endpoint == endpoint,
                      liveOffer(op.sessionId)?.1.prompt?.id == prompt.id else { throw PhoneOperationError.stale }
                let decision = try op.decision(for: prompt)
                try await receipt("validated")
                try validate()
                _ = try managed.claimRemotePrompt(promptID: prompt.id, claimantID: command.phoneID,
                    sessionID: entry.sessionKey, threadID: entry.target.thread,
                    turnID: prompt.turnID, expectedRevision: prompt.revision)
                let request = RemoteActionRequest(id: uuid, claimantID: command.phoneID, sessionID: entry.sessionKey,
                    threadID: entry.target.thread, turnID: prompt.turnID, promptID: prompt.id,
                    expectedRevision: prompt.revision, decision: decision)
                let result = try await managed.respondToRemote(request) {
                    try validate()
                    attempted = true
                }
                guard case .committed = result else { throw PhoneOperationError.conflict }
                for _ in 0..<30 {
                    let current = managed.remoteLedgerSnapshot().prompts[prompt.id]
                    if current?.resolvedAt != nil || current?.observedAt != nil { break }
                    try await Task.sleep(for: .milliseconds(120))
                }
                guard let current = managed.remoteLedgerSnapshot().prompts[prompt.id], current.operationID == uuid,
                      current.observedAt != nil || (current.resolvedAt != nil && current.resolutionSource == .codex)
                else { throw PhoneOperationError.unknown }
            } else {
                let channel = try ManagedPhoneChannel(binding: entry)
                defer { channel.close() }
                try await channel.connect()
                try validate()
                try await receipt("validated")
                func validateOffer() throws {
                    try validate()
                    guard liveOffer(op.sessionId)?.1.id == offer.id else { throw PhoneOperationError.stale }
                }
                func beforeWrite() throws {
                    try validateOffer()
                    try journal.update { try $0.claimPhoneControl(entry.target, turn: op.turnId, interrupt: op.action == .pause) }
                    attempted = true
                }
                if let control = try op.control() {
                    expectedTurn = try await channel.followUp(turn: op.turnId, text: control.text,
                                                              client: control.client, validate: validateOffer, beforeStart: beforeWrite)
                } else {
                    try await channel.interrupt(turn: op.turnId, validate: beforeWrite)
                }
            }
            remoteOffers.removeValue(forKey: op.sessionId)
            try await receipt("codexAccepted")
            let evidence = try await refreshRemoteTarget(entry, operation: op, command: command,
                                                          expected: expectedTurn, endpoint: endpoint, service: service)
            try await service.reply(to: command, type: "session.event", payload: evidence.message)
            try await receipt("observed", evidence: evidence.evidence)
        } catch {
            let reason: PhoneOperationError = attempted ? .unknown : (error as? PhoneOperationError ?? .rejected)
            if attempted, let id = command.payload["sessionId"] as? String { remoteOffers.removeValue(forKey: id) }
            var payload = command.payload.filter { ["operationId", "codexInstanceId", "sessionId", "turnId", "requestId"].contains($0.key) }
            payload["sourceDeviceId"] = service.identity.deviceId
            payload["receiptVersion"] = version + 1
            payload["state"] = reason.rawValue
            payload["updatedAt"] = ISO8601DateFormatter().string(from: Date())
            try? await service.reply(to: command, type: "decision.receipt", payload: payload)
        }
    }

    private func refreshRemoteTarget(_ entry: PhoneGuard, operation op: PhoneOperation, command: PhoneRequest,
                                     expected: String, endpoint: Endpoint, service: MacPairingService) async throws
        -> (message: [String: Any], evidence: [String: Any]) {
        guard let profile = book.members(entry.poolID).first(where: { $0.id == entry.profileID }) else { throw PhoneOperationError.unknown }
        let threads: [LiveThread]
        let daily = entry.target.environment == .daily
        if daily {
            threads = try await accounts.observeMain(profile, usage: journal.state.usageCursors)
        } else {
            threads = try await accounts.observe(profile, receipts: [:], usage: journal.state.usageCursors,
                tracked: Set(journal.state.records.values.filter { $0.poolID == entry.poolID }.map(\.target)))
        }
        guard online, service.authorized(command), pairingService === service, try entry.endpoint() == endpoint,
              journal.state.guards[entry.poolID]?.authorization == entry.guardGrant,
              journal.state.records[op.sessionId]?.authorization == entry.recordGrant,
              let thread = threads.first(where: { !$0.usageOnly && $0.observation.target == entry.target }),
              thread.observation.turn == expected else { throw PhoneOperationError.unknown }
        try reconcile(threads, account: profile, instance: daily ? nil : endpoint.instance,
                      main: daily ? journal.state.guards[entry.poolID] : nil)
        let payload = phoneSnapshot(hostID: service.identity.deviceId)
        guard let instance = (payload["instances"] as? [[String: Any]])?.first(where: { $0["codexInstanceId"] as? String == op.codexInstanceId }),
              let session = (instance["sessions"] as? [[String: Any]])?.first(where: { $0["sessionId"] as? String == op.sessionId }),
              let base = service.lastSnapshot(for: command) else { throw PhoneOperationError.unknown }
        return try op.event(session: session, base: base)
    }

    private func refreshRemoteOffers(_ service: MacPairingService) async {
        guard !accounts.switchingInstance, busy == nil else { return }
        let enabled = online && service.hasSubscribers && service.phones.contains { $0.managed && $0.connected }
        for (id, channel) in remoteOfferChannels where !remoteOperations.contains(channel.binding.poolID) {
            let status = journal.state.records[id]?.status
            if !enabled || (status != .approval && status != .answer) || channel.remoteInvalidated
                || PhoneGuard.resolve(id, book: book, watch: journal.state) != channel.binding
                || (try? channel.binding.endpoint()) != channel.endpoint {
                remoteOfferChannels.removeValue(forKey: id)?.close()
            }
        }
        guard enabled else { remoteOffers.removeAll(); return }
        remoteOffers = remoteOffers.filter { liveOffer($0.key) != nil }
        for (id, record) in journal.state.records {
            guard pairingService === service, !Task.isCancelled, !accounts.switchingInstance, busy == nil else { return }
            guard let entry = PhoneGuard.resolve(id, book: book, watch: journal.state),
                  !remoteOperations.contains(entry.poolID), remoteOffers[id] == nil, (try? entry.endpoint()) != nil else { continue }
            if let offer = entry.control(for: record) {
                remoteOffers[id] = (entry, offer)
                continue
            }
            do {
                let channel: ManagedPhoneChannel
                if let existing = remoteOfferChannels[id] { channel = existing }
                else {
                    channel = try ManagedPhoneChannel(binding: entry)
                    remoteOfferChannels[id] = channel
                    try await channel.connect()
                    guard !accounts.switchingInstance, busy == nil, pairingService === service,
                          PhoneGuard.resolve(id, book: book, watch: journal.state) == entry else { throw PhoneOperationError.stale }
                    try await channel.configureRemoteManagement(sessionID: entry.sessionKey, target: entry.target)
                }
                guard let prompt = channel.remotePrompts.first(where: { $0.turnID == record.observedTurn }) else { continue }
                let kind: PhoneOffer.Kind = prompt.kind == .question ? .question : .approval
                remoteOffers[id] = (entry, PhoneOffer(kind: kind, turn: prompt.turnID, prompt: prompt))
            } catch {
                remoteOfferChannels.removeValue(forKey: id)?.close()
            }
        }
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
                    await refreshRemoteOffers(service)
                    if service.hasSubscribers {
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

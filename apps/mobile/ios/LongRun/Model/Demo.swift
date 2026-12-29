#if DEBUG && targetEnvironment(simulator)
    import Foundation

    /// Entirely in-memory. No phone identity, network, Keychain or disk is used in this mode.
    enum Demo {
        // Use the same whole-second precision as signed ISO 8601 snapshots.
        private static var stamp: Date { Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)) }
        static func prompt(_ id: String, kind: Prompt.Kind, question: String, options: [String] = []) -> Prompt {
            let actions: [Action]
            switch kind {
            case .question: actions = [.answer]
            case .approval: actions = [.approve, .reject]
            case .followUp: actions = [.followUp]
            case .pause: actions = [.pause]
            case .resume: actions = [.resume]
            }
            return Prompt(
                requestId: "req-" + id, turnId: "turn-" + id, revision: 1, kind: kind, text: question,
                questions: kind == .question ? [.init(id: "q1", text: question, options: options)] : [],
                actions: actions, expiresAt: stamp.addingTimeInterval(3600),
                scopes: kind == .question || kind == .approval ? [.decisions] : [.controls])
        }

        static func device(
            _ id: String, _ name: String, instances: [CodexInstance],
            accounts: [CatalogAccount] = [], pools: [Pool] = [], online: Bool = true,
            managed: Bool = false, scopes: [Scope] = Scope.allCases
        ) -> DeviceState {
            let binding = DeviceBinding(
                tenantId: "demo", pairingId: "pair-" + id, pairingVersion: 1, revocationVersion: 0, deviceId: id,
                phoneDeviceId: "phone-test", displayName: name, relay: URL(string: managed ? "wss://localhost" : "wss://demo.invalid")!,
                devicePublicKey: Data(repeating: 0x92, count: 32).base64URL,
                agreementPublicKey: Data(repeating: 0x43, count: 32).base64URL, scopes: scopes)
            let snapshot = DeviceSnapshot(
                deviceId: id, snapshotVersion: 1,
                lastSyncedAt: stamp.addingTimeInterval(online ? 0 : -3600),
                instances: instances, accounts: accounts, pools: pools, catalogVersion: managed ? 1 : nil, catalogComplete: managed ? true : nil, supportsReorder: managed ? true : nil)
            return DeviceState(
                record: .init(binding: binding, snapshot: snapshot, generation: 1, sequence: 1),
                link: online ? .ready : .offline, capabilities: Wire.supported,
                freshUntil: online ? .distantFuture : .distantPast)
        }

        static func fixtures(managed: Bool = false) -> [DeviceState] {
            let landing = GuardSession(
                sessionId: "landing", title: "Landing page QA", state: .waitingForDecision, quota: 68,
                sourceRevision: 1,
                pendingDecision: prompt(
                    "navigation", kind: .question,
                    question: "下一步采用哪种导航方案？", options: ["侧边栏导航", "顶部导航"]))
            let night = GuardSession(
                sessionId: "night", title: "夜间任务", state: .waitingForApproval, quota: 23, sourceRevision: 1,
                pendingDecision: prompt("night", kind: .approval, question: "是否批准本轮更新预览环境？"))
            let research = GuardSession(
                sessionId: "research", title: "Orca 交互研究", state: .running, quota: 84, sourceRevision: 1,
                controls: [prompt("research", kind: .pause, question: "暂停会话")])
            let adapter = GuardSession(
                sessionId: "adapter", title: "API adapter review", state: .completed, quota: 5, sourceRevision: 1,
                goalStatus: "兼容性评审已结束",
                result: .init(source: .harness, turnId: "adapter", text: "已整理本轮的接口兼容性结论，供你查看。"),
                controls: [prompt("next", kind: .followUp, question: "下一步要求")])
            let studio = device(
                "macbook", "MacBook Pro · 工作室",
                instances: [
                    .init(codexInstanceId: "main", displayName: "Codex · 主窗口", sessions: [landing, night, research])
                ],
                accounts: [
                    .init(
                        accountRecordId: "yu", displayName: "yu@example.com", planType: "Plus",
                        localAuthorization: .verified, quota: 78, poolId: "studio", fiveHour: 90, weekly: 78),
                    .init(
                        accountRecordId: "design", displayName: "design@example.com", planType: "Plus",
                        localAuthorization: .verified, quota: 56, poolId: "design"),
                    .init(
                        accountRecordId: "research", displayName: "research@example.com", planType: "Pro", harness: "claude", subscriptionUntil: stamp.addingTimeInterval(900000),
                        localAuthorization: .verified, quota: 34, poolId: "research"),
                ],
                pools: [
                    .init(poolId: "studio", name: "创作池"), .init(poolId: "design", name: "设计池"),
                    .init(poolId: "research", name: "研究池"),
                ], managed: managed)
            let home = device(
                "macmini", "Mac mini · 家庭服务器",
                instances: [
                    .init(codexInstanceId: "main", displayName: "Codex · 工作室", sessions: [adapter])
                ],
                accounts: [
                    .init(
                        accountRecordId: "yu", displayName: "home@example.com", planType: "Plus",
                        localAuthorization: .verified, quota: 64, poolId: "home"),
                    .init(
                        accountRecordId: "home2", displayName: "家庭备用账号", planType: "Plus",
                        localAuthorization: .required, quota: nil, poolId: "home"),
                ], pools: [.init(poolId: "home", name: "家庭池")], online: false)
            return [studio, home]
        }

        static func extra(scopes: [Scope]) -> DeviceState {
            let pending = GuardSession(
                sessionId: "landing", title: "Landing page QA", state: .waitingForDecision, sourceRevision: 1,
                pendingDecision: prompt("review", kind: .question, question: "还需要补充哪些说明？"))
            let finished = GuardSession(
                sessionId: "landing", title: "首页改版", state: .completed, quota: 90, sourceRevision: 1,
                result: .init(source: .harness, turnId: "review", text: "本轮已整理首页的两种布局，供你比较。"),
                controls: [prompt("followup", kind: .followUp, question: "下一步要求")])
            return device(
                "extra", "Mac Studio · 设计室",
                instances: [
                    .init(codexInstanceId: "main", displayName: "Codex · 主窗口", sessions: [pending]),
                    .init(codexInstanceId: "design", displayName: "Codex · 设计", sessions: [finished]),
                ], scopes: scopes)
        }
    }

    extension MobileStore {
        /// Simulate host events separately from receipts. The UI always goes through DeviceState.
        func simulate(_ command: Submission) async {
            let id = command.targetDeviceId
            let key = SessionKey(deviceId: id, codexInstanceId: command.codexInstanceId, sessionId: command.sessionId)
            do {
                for (index, phase) in [ReceiptState.relayed, .hostReceived, .validated, .codexAccepted, .observed]
                    .enumerated()
                {
                    try await Task.sleep(for: .milliseconds(index == 0 ? 1450 : 550))
                    try change(id) { host in
                        guard let snapshot = host.snapshot, var session = snapshot.session(key),
                            session.prompts.contains(where: { $0.requestId == command.requestId })
                        else { throw ClientError.stale }
                        if phase == .observed {
                            session.pendingDecision = nil
                            session.sourceRevision += 1
                            let paused = command.action == .pause
                            session.state = paused ? .paused : .running
                            session.controls = [
                                Demo.prompt(
                                    command.operationId, kind: paused ? .resume : .pause,
                                    question: paused ? "继续会话" : "暂停会话")
                            ]
                            let event = SessionEvent(
                                eventId: "evt-" + command.operationId,
                                eventType: command.action.confirmation, deviceId: id,
                                codexInstanceId: key.codexInstanceId, sessionId: key.sessionId,
                                baseSnapshotVersion: snapshot.snapshotVersion,
                                nextSnapshotVersion: snapshot.snapshotVersion + 1, lastSyncedAt: .now,
                                session: session, operationId: command.operationId,
                                turnId: command.turnId, requestId: command.requestId)
                            try host.apply(
                                event, sequence: host.record.sequence + 1, validUntil: .distantFuture, now: .now)
                        }
                        let evidence = host.record.operations.first { $0.id == command.operationId }?.eventEvidence
                        let receipt = Receipt(
                            operationId: command.operationId, sourceDeviceId: id, codexInstanceId: key.codexInstanceId,
                            sessionId: key.sessionId, turnId: command.turnId, requestId: command.requestId,
                            receiptVersion: index + 1, state: phase, observedEvidence: evidence, updatedAt: .now)
                        try host.receive(
                            receipt, sequence: host.record.sequence + 1, validUntil: .distantFuture, now: .now)
                    }
                }
            } catch {
                try? change(id) { $0.failClosed(.offline) }
            }
        }
    }

    extension DeviceState {
        mutating func simulate(_ edit: AccountEdit) throws {
            guard var copy = snapshot, pendingAccount == edit,
                  let index = copy.accounts.firstIndex(where: { $0.id == edit.accountId }) else { throw ClientError.stale }
            switch edit.action {
            case .reorder:
                let rows = Dictionary(uniqueKeysWithValues: copy.accounts.map { ($0.id, $0) })
                copy.accounts = (edit.accountIds ?? []).compactMap { rows[$0] }
            case .move: copy.accounts[index].poolId = edit.poolId
            case .refresh, .switchMain: throw ClientError.restricted
            }
            copy.snapshotVersion += 1
            copy.catalogVersion = copy.snapshotVersion
            copy.appliedOperationId = edit.operationId
            try replace(copy, sequence: record.sequence + 1, validUntil: .distantFuture, now: .now)
        }

        mutating func simulate(_ edit: PoolEdit) throws {
            guard var copy = snapshot, pendingPool == edit else { throw ClientError.stale }
            let id = edit.poolId ?? UUID().uuidString
            if edit.delete == true { copy.pools.removeAll { $0.id == id } }
            else if let i = copy.pools.firstIndex(where: { $0.id == id }) { copy.pools[i] = Pool(poolId: id, name: edit.name) }
            else { copy.pools.append(Pool(poolId: id, name: edit.name)) }
            for i in copy.accounts.indices {
                if edit.accountIds.contains(copy.accounts[i].id) {
                    copy.accounts[i].poolId = id
                } else if copy.accounts[i].poolId == id {
                    copy.accounts[i].poolId = nil
                }
            }
            copy.snapshotVersion += 1
            copy.appliedOperationId = edit.operationId
            copy.lastSyncedAt = .now
            try replace(copy, sequence: record.sequence + 1, validUntil: .distantFuture, now: .now)
        }
    }
#endif

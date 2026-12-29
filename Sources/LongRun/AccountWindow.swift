import AppKit
import LongRunCore
import LongRunCodex

extension PanelModel {
    func guardAccountID(_ poolID: UUID) -> UUID? {
        guard let binding = journal.state.guards[poolID] else { return nil }
        if let accountID = binding.accountID { return accountID }
        return journal.state.records.values.first {
            $0.poolID == poolID && $0.target.environment == binding.environment
        }.flatMap {
            if case .isolated(let id) = $0.target.environment { return id }
            return nil
        }
    }

    func openGuardCodex(_ poolID: UUID) {
        guard let binding = journal.state.guards[poolID] else {
            flash("找不到这个守护 Codex。")
            return
        }
        if binding.environment == .daily {
            perform("正在打开主窗口") { [self] in try await showMainWindow() }
            return
        }
        let accountID = guardAccountID(poolID)
        guard let accountID else {
            flash("无法确认这个守护 Codex 的窗口归属，请先核对进程。", for: 10)
            return
        }
        guard let endpoint = Desktop.running(accountID), endpoint.instance.uuidString == binding.host else {
            recoverGuard(poolID)
            return
        }
        do {
            try Desktop.activate(accountID)
            foregroundAccount = accountID
            window = accountID
            windowPoolID = poolID
        } catch { failure(error) }
    }

    func rotateGuard(_ pool: ResourcePool, source: Profile, endpoint: Endpoint?, threads: [LiveThread], manualRecovery: Bool = false) async -> Bool {
        let id = pool.id
        let epoch = connectionEpoch
        let mainEndpoint = endpoint == nil ? Desktop.mainEndpoint() : nil
        var transferring = false
        guard !demo, rotatingPool == nil, let binding = journal.state.guards[id], !binding.isMonitor, binding.accountID == source.id,
              endpoint != nil || mainEndpoint != nil,
              (binding.environment == .daily) == (endpoint == nil),
              let reading = source.current(at: Date()), reading.lowForGuard,
              rotationChecks[id] != .distantFuture, manualRecovery || reading.checked > (rotationChecks[id] ?? .distantPast) else { return false }
        let events = threads.filter { !$0.usageOnly }.map(\.observation)
        let targets = events.map(\.target)
        let migration = journal.state.rotationTargets(pool: id, observed: events)
        let pending = events.filter(\.requiresHandoff)
        func note(_ text: String) {
            guard journal.state.guards[id] == binding, rotationNotes[id] != text else { return }
            rotationNotes[id] = text
            flash(text, for: 10)
        }
        func notify(_ kind: Notice, event: String) {
            for target in targets.sorted(by: { $0.id < $1.id }).prefix(1) {
                var shouldPost = false
                try? journal.update { state in
                    shouldPost = state.notifyOnce(kind, target: target, event: event)
                }
                if shouldPost { self.notify?(kind, target); break }
            }
        }
        func valid() -> Bool {
            guard let migration, let currentTargets = journal.state.rotationTargets(pool: id, observed: events),
                  Set(migration) == Set(currentTargets),
                  online, connectionEpoch == epoch, manualRecovery || busy == nil, !Task.isCancelled,
                  journal.state.guards[id] == binding, book.pool(id) == pool, !activeAPIs.contains(id),
                  !remoteOperations.contains(id),
                  transferring || (endpoint == nil ? Desktop.mainEndpoint() == mainEndpoint : Desktop.running(source.id) == endpoint),
                  let current = guardMembers(in: id).first(where: { $0.id == source.id && $0.owner == source.owner })
            else { return false }
            return journal.state.canRotate(pool: pool, account: current, host: binding.host, observed: events, at: Date(), manualRecovery: manualRecovery)
        }
        guard let migration, valid() else {
            let reason: String
            if events.contains(where: { $0.activity.needsPerson }) { reason = "有会话等待审批或回答" }
            else if events.contains(where: { $0.input == .queued || $0.input == .editing }) { reason = "有未处理的输入" }
            else if migration == nil { reason = "守护记录与实时会话不一致，请核对窗口" }
            else if events.contains(where: { !$0.activity.permitsRestart && $0.activity != .running }) { reason = "无法确认部分会话的运行状态" }
            else if pending.isEmpty { reason = "暂无需要接续的回合" }
            else { reason = "账号或会话状态已变化，正在重新核对" }
            note("额度 ≤ 2%，" + reason + "。")
            return false
        }
        rotatingPool = id
        defer { rotatingPool = nil }
        rotationChecks[id] = reading.checked
        note("额度 ≤ 2%，正在核对同池备用账号")
        var interruptRequested = false
        do {
            guard let next = try await verifiedGuardCandidates(in: id, replacing: source.id, manualRecovery: manualRecovery).first else {
                note("额度 ≤ 2%，同池暂无可用且额度超过 2% 的空闲账号。")
                notify(.exhausted, event: "no-available-account-\(pending.map { $0.turn }.sorted().joined(separator: ","))")
                return false
            }
            func validate() throws {
                guard valid(), let member = guardMembers(in: id).first(where: {
                    $0.id == next.id && $0.owner == next.owner && $0.account == next.account && $0.account != source.account
                }), let quota = member.current(at: Date()), !quota.lowForGuard,
                quota.usable(at: Date(), for: member.account) else { throw CodexIssue.mainChanged }
            }
            try validate()
            if endpoint != nil, !migration.isEmpty, try await !accounts.canRestore(next, targets: migration, guardIndex: pool.environmentID) {
                note("备用账号无法读取原会话，已保留运行中的任务。")
                notify(.manual, event: "cannot-restore-\(next.id.uuidString)")
                return false
            }
            try validate()
            guard Desktop.running(next.id) == nil else { throw CodexIssue.ownership }
            var draft: MainDraft?
            func stopSource() async throws {
                try validate()
                _ = try journal.state.checkRotationClaims(pending, binding: binding)
                note("正在核对会话，准备切换至 " + next.displayName)
                draft = Desktop.captureDraft(endpoint: endpoint ?? mainEndpoint, threads: targets.map(\.thread))
                func markInterrupt() {
                    if !interruptRequested { retainDraft(draft) }
                    interruptRequested = true
                    rotationChecks[id] = .distantFuture
                }
                try await accounts.stopForRotation(events, source: source, endpoint: endpoint,
                                                   beforeInterrupt: markInterrupt, validate: validate)
                try validate()
            }
            // A terminal quota failure needs no interrupt. Keep read-only
            // failures retryable until the window is actually about to close.
            func confirmClose() throws {
                try validate()
                if !interruptRequested { retainDraft(draft) }
                rotationChecks[id] = .distantFuture
                transferring = true
            }
            let destination: Endpoint
            if let endpoint {
                destination = try await accounts.openInstance(next, poolID: id, environment: pool.environmentID,
                    background: true, managed: true, replacing: (source.id, endpoint), expectedSource: source,
                    beforeClose: stopSource, confirmIdle: confirmClose, validate: validate)
            } else {
                try await accounts.switchMain(to: next, controlled: true, expected: mainEndpoint,
                    expectedSource: source, rotation: events, beforeClose: stopSource,
                    confirmIdle: confirmClose, validate: validate)
                guard let current = Desktop.mainEndpoint() else { throw CodexIssue.mainControl }
                destination = current
            }
            try await finishRotation(binding, pool: pool, epoch: epoch, to: next, destination: destination,
                                     targets: migration, pending: pending, draft: draft, manual: manualRecovery)
            return true
        } catch {
            if interruptRequested || transferring {
                note(CodexIssue.mainInterrupted.message)
                notify(.uncertain, event: "rotation-uncertain-\(rotationChecks[id]?.timeIntervalSince1970 ?? 0)")
            } else {
                note("额度 ≤ 2%，未能完成切换前检查，未中断任务。请核对备用账号、会话和输入队列后重试。")
                notify(.exhausted, event: "rotation-failed-\(pending.map { $0.turn }.sorted().joined(separator: ","))")
            }
            return false
        }
    }

    // After launch, the verified destination owns the instance even if the
    // server loses a continuation reply. Persist the owner and all one-shot
    // claims in a single journal write before sending the first continuation.
    private func finishRotation(_ binding: CodexGuard, pool: ResourcePool, epoch: UUID, to next: Profile,
                                destination: Endpoint, targets: [Target], pending: [Observation],
                                draft: MainDraft?, manual: Bool) async throws {
        let id = pool.id
        let main = binding.environment == .daily
        func sameWindow() -> Bool {
            if main { return Desktop.mainEndpoint() == destination }
            return destination.belongs(to: pool) && Desktop.running(next.id) == destination
        }
        guard journal.state.guards[id] == binding, !binding.isMonitor, book.pool(id) == pool,
              !destination.isNative, sameWindow() else { throw CodexIssue.ownership }
        let host = main ? PrivateFiles.fingerprint("local", next.owner) : destination.instance.uuidString
        try applyHandoff(pool: id, from: targets, to: next, host: host, claiming: pending)
        if main { recognizedMain = nil }
        else { window = next.id; windowPoolID = id }
        pendingWake = true
        let newBinding = journal.state.guards[id]
        let migrated = journal.state.records.values.filter { $0.poolID == id }
        func validateDestination() throws {
            try Task.checkCancellation()
            guard online, epoch == connectionEpoch, manual || busy == nil, sameWindow(),
                  journal.state.guards[id] == newBinding, newBinding?.accountID == next.id,
                  book.pool(id) == pool, !activeAPIs.contains(id), !remoteOperations.contains(id),
                  migrated.allSatisfy({ journal.state.records[$0.target.id] == $0 }),
                  let member = guardMembers(in: id).first(where: {
                      $0.id == next.id && $0.account == next.account && $0.owner == next.owner && !$0.needsLogin
                  }), let quota = member.current(at: Date()), !quota.lowForGuard,
                  quota.usable(at: Date(), for: member.account) else { throw CodexIssue.mainChanged }
        }
        do {
            try validateDestination()
            if !pending.isEmpty {
                if main {
                    try await accounts.resumeMain(pending, to: next, validate: validateDestination)
                } else {
                    try await accounts.continueGuard(pending, profile: next, endpoint: destination, validate: validateDestination)
                }
            }
            try validateDestination()
        } catch {
            guard journal.state.guards[id] == newBinding else { throw error }
            let message = "已切换至 " + next.displayName + "，未确认全部任务已继续。请核对原会话和输入队列，避免重复发送。"
            rotationChecks[id] = .distantFuture
            rotationNotes[id] = message
            if let target = migrated.first?.target {
                var post = false
                try? journal.update { state in
                    post = state.notifyOnce(.uncertain, target: target, event: "unconfirmed-" + destination.instance.uuidString)
                }
                if post { notify?(.uncertain, target) }
            }
            flash(message, for: 14)
            return
        }
        rotationChecks[id] = nil
        rotationNotes[id] = nil
        flash("已切换至 " + next.displayName + (pending.isEmpty ? "，请核对原会话" : "，原任务已继续"), for: 10)
        await returnToDraft(draft, destination: destination, account: main ? nil : next.id)
    }

    func applyHandoff(pool: UUID, from targets: [Target], to next: Profile, host: String,
                      claiming pending: [Observation] = []) throws {
        guard Set(targets.map(\.thread)).count == targets.count,
            Set(targets) == Set(journal.state.records.values.filter { $0.poolID == pool }.map(\.target)),
            next.poolID == pool, next.source == nil, !host.isEmpty else { throw CodexIssue.ownership }
        let main = journal.state.guards[pool]?.environment == .daily
        let replacements = Dictionary(uniqueKeysWithValues: targets.map { target in
            (target, Target(environment: main ? .daily : .isolated(next.id), host: host, account: next.account,
                            workspace: target.workspace, thread: target.thread))
        })
        let migrated = Dictionary(uniqueKeysWithValues: replacements.values.map { ($0.thread, $0) })
        try journal.update { state in
            guard let binding = state.guards[pool], migrated.values.allSatisfy({ state.records[$0.id] == nil })
            else { throw CodexIssue.ownership }
            if !pending.isEmpty { try state.claimRotation(pending, binding: binding) }
            try state.switchCodex(pool: pool, accountID: next.id, account: next.account, host: host)
            try state.migrateCodexSessions(migrated, pool: pool)
        }
        conversations = conversations.map { item in
            guard let target = replacements[item.target] else { return item }
            return Conversation(target: target, title: item.title, status: .disconnected, note: "已切换账号，等待重新核对",
                                resumed: item.resumed, project: item.project, recent: item.recent)
        }
    }

    func isOpen(_ profile: Profile) -> Bool {
        launchingAccountIDs.contains(profile.id) || window == profile.id
            || (!demo && profile.source == nil && Desktop.running(profile.id) != nil)
    }

    func independentLaunchBlock(_ profile: Profile) -> String? {
        if launchingAccountIDs.contains(profile.id) { return "正在启动 Codex" }
        if usedByGuard(profile) { return "资源池正在守护，请从守护列表打开窗口" }
        return nil
    }

    private func usedByGuard(_ profile: Profile) -> Bool {
        mainGuard?.accountID == profile.id || profile.poolID.map(guardedPool) == true
            || journal.state.records.values.contains { $0.target.environment == .isolated(profile.id) }
    }

    func confirmIsolatedRestart(name: String, previous: String? = nil) throws {
        guard !demo, !snapshot else { throw CodexIssue.ownership }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if let previous {
            alert.messageText = "将同池独立窗口从「" + previous + "」切换到「" + name + "」？"
        } else {
            alert.messageText = "重开独立 Codex 并启用续跑？"
        }
        alert.informativeText = "只会重开这个独立实例，保留池内项目和会话，不会自动发送消息。" +
            "当前窗口没有实时控制连接，无法确认任务和草稿。请确认所有任务已停止、审批已处理并保存草稿，再关闭并重开。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "已保存，重开窗口")
        guard alert.runModal() == .alertSecondButtonReturn else { throw CancellationError() }
    }

    // Only a native window in this exact pool can be manually replaced from
    // an account row. A managed renderer requires its own guard workflow.
    func nativePeer(for profile: Profile, running: (UUID) -> Endpoint?) throws -> (Profile, Endpoint)? {
        guard let pool = book.pool(profile.poolID), pool.mode == .codex else { return nil }
        let peers = book.members(pool.id).compactMap { member -> (Profile, Endpoint)? in
            guard member.id != profile.id, member.source == nil, let endpoint = running(member.id),
                  endpoint.poolID == pool.id, endpoint.environmentID == pool.environmentID else { return nil }
            return (member, endpoint)
        }
        guard let peer = peers.first else { return nil }
        guard peers.count == 1, peer.1.isNative, !usedByGuard(peer.0), !usedByGuard(profile),
              !launchingAccountIDs.contains(peer.0.id), !openingIsolatedIDs.contains(peer.0.id)
        else { throw CodexIssue.instanceBusy }
        return peer
    }

    func openIsolatedWindow(_ profile: Profile, poolID: UUID?, background: Bool = false, managed: Bool = false) async throws -> Endpoint {
        guard openingIsolatedIDs.insert(profile.id).inserted else { throw StorageError.busy }
        defer { openingIsolatedIDs.remove(profile.id) }
        let epoch = connectionEpoch
        let pool = book.pool(poolID)
        let peer = try managed ? nil : nativePeer(for: profile, running: Desktop.running)
        if let (old, _) = peer {
            try confirmIsolatedRestart(name: profile.displayName, previous: old.displayName)
        }
        var draft: MainDraft?
        let destination = try await accounts.openInstance(profile, poolID: poolID, environment: pool?.environmentID,
            background: background, managed: managed, replacing: peer.map { ($0.0.id, $0.1) }, expectedSource: peer?.0,
            beforeClose: { [self] in
                guard let (old, source) = peer else { return }
                draft = Desktop.captureDraft(endpoint: source, threads: [], manualAccount: old.id)
                retainDraft(draft)
            }, validate: { [self] in
                guard online, epoch == connectionEpoch, book.pool(poolID) == pool,
                      book.accounts.contains(where: {
                          $0.id == profile.id && $0.owner == profile.owner && $0.account == profile.account && $0.poolID == poolID
                      }) else { throw PoolIssue.outdated }
                if let (old, _) = peer {
                    guard !usedByGuard(old), !usedByGuard(profile), book.members(poolID).contains(where: {
                        $0.id == old.id && $0.owner == old.owner && $0.account == old.account
                    }) else { throw PoolIssue.outdated }
                }
            })
        if let (old, _) = peer {
            if window == old.id { window = profile.id; windowPoolID = poolID }
            openAccountIDs.remove(old.id)
            await returnToDraft(draft, destination: destination, account: profile.id)
        }
        return destination
    }

    func launchAccount(_ id: UUID) {
        guard current == .home, busy == nil, let profile = book.accounts.first(where: { $0.id == id }),
              profile.source != .apiKey, independentLaunchBlock(profile) == nil else { return }
        if profile.source == .cockpit && book.pending != nil {
            push(.credentials)
            flash("请先继续或取消上一次登录，再启动此账号。")
            return
        }
        if profile.source == .cockpit || (profile.needsLogin && profile.source == nil) {
            signIn(existing: profile, launchAfterLogin: true)
            return
        }
        let epoch = connectionEpoch
        launchingAccountIDs.insert(id)
        Task { [self] in
            defer {
                launchingAccountIDs.remove(id)
                updateForeground()
                didChange?()
            }
            do {
                if demo {
                    try await Task.sleep(for: .milliseconds(300))
                    guard epoch == connectionEpoch else { return }
                    if let foregroundAccount { openAccountIDs.insert(foregroundAccount) }
                    openAccountIDs.insert(id)
                    foregroundAccount = id
                } else {
                    try await showAccount(profile)
                }
            } catch { failure(error) }
        }
    }

    func showAccount(_ profile: Profile) async throws {
        guard !demo else { return }
        guard !usedByGuard(profile) else { throw PoolIssue.apiGuardConflict }
        if profile.source == .linkedCodex {
            let linked: Profile
            do {
                linked = try await accounts.linkedProfile(name: profile.name, matching: profile)
            } catch let error as CodexIssue where error == .identity || error == .localLogin {
                try commit { book in
                    guard let i = book.accounts.firstIndex(where: { $0.id == profile.id }) else { throw PoolIssue.unknown }
                    book.accounts[i].needsLogin = true
                    book.accounts[i].readFailed = true
                }
                if foregroundAccount == profile.id { foregroundAccount = nil }
                push(.loginChanged(profile.id))
                return
            }
            try commit { book in
                guard let i = book.accounts.firstIndex(where: { $0.id == linked.id }) else { throw PoolIssue.unknown }
                book.accounts[i] = linked
            }
            try await Desktop.showMain()
            if let main = try Desktop.mainApplication(), let start = main.launchDate {
                recognizedMain = (main.processIdentifier, start, linked.id, Date())
            }
        } else {
            guard profile.source == nil else { throw CodexIssue.ownership }
            if Desktop.running(profile.id) != nil {
                try Desktop.activate(profile.id)
            } else if try await accounts.activateMainIfCurrent(profile, recognized: recognizedMain?.id == profile.id) {
                foregroundAccount = profile.id
                openAccountIDs.insert(profile.id)
                return
            } else {
                try await readAccount(profile, requireModel: true)
                guard let fresh = book.accounts.first(where: { $0.id == profile.id }), !usedByGuard(fresh) else { throw PoolIssue.outdated }
                _ = try await openIsolatedWindow(fresh, poolID: fresh.poolID)
            }
            // A window switch must not move a guard to another account.
            if window == nil || (window != profile.id && conversations.isEmpty) {
                window = profile.id
                windowPoolID = Desktop.running(profile.id)?.poolID
                guardCandidates = []
                pendingWake = true
            }
        }
        openAccountIDs.insert(profile.id)
        foregroundAccount = profile.id
    }

    func openCurrentCodex() {
        perform("正在打开本机 Codex") { [self] in
            try await showMainWindow()
            home()
        }
    }

    private func windowTargets() -> [pid_t: UUID] {
        var result = [pid_t: UUID]()
        for account in book.accounts where account.source == nil {
            if let pid = Desktop.running(account.id)?.desktop { result[pid] = account.id }
        }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Installation.bundleID)
            .filter { !$0.isTerminated && result[$0.processIdentifier] == nil && (try? Desktop.defaultDirectory($0.processIdentifier)) == true }
        if others.count == 1, let recognizedMain, recognizedMain.pid == others[0].processIdentifier,
           recognizedMain.start == others[0].launchDate, let id = recognizedMain.id, openingIsolatedIDs.isEmpty,
           Date().timeIntervalSince(recognizedMain.checked) < 90, book.accounts.contains(where: { $0.id == id }) {
            result[others[0].processIdentifier] = id
            return result
        }
        return result
    }

    func updateForeground(_ activated: NSRunningApplication? = nil) {
        guard !demo else { return }
        let targets = windowTargets()
        let opened = Set(targets.values)
        if opened != openAccountIDs { openAccountIDs = opened }
        let front = activated ?? NSWorkspace.shared.frontmostApplication
        let next: UUID?
        if let front, front.bundleIdentifier == Installation.bundleID {
            next = targets[front.processIdentifier]
        } else if let foregroundAccount, targets.values.contains(foregroundAccount) {
            next = foregroundAccount
        } else {
            next = targets.count == 1 ? targets.values.first : nil
        }
        if next != foregroundAccount { foregroundAccount = next }
    }
}

extension PanelModel {
    /// The recovery button runs inside perform(), with polling suspended.
    func recoverLowQuota(_ binding: CodexGuard, source: Profile, epoch: UUID) async throws -> Bool {
        let id = binding.poolID
        while updating { try await Task.sleep(for: .milliseconds(60)) }
        guard online, epoch == connectionEpoch, journal.state.guards[id] == binding,
              let pool = book.pool(id), binding.environmentID == pool.environmentID else { throw PoolIssue.outdated }
        let wasLow = source.history.last?.lowForGuard == true
        do { try await readAccount(source) }
        catch {
            if !wasLow { throw error }
        }
        guard let current = guardMembers(in: id).first(where: { $0.id == source.id }),
              journal.state.guards[id] == binding, epoch == connectionEpoch else { throw PoolIssue.outdated }
        let fresh = current.current(at: Date())
        guard fresh?.lowForGuard ?? wasLow else { return false }
        let main = binding.environment == .daily
        let endpoint = main ? Desktop.mainEndpoint() : Desktop.running(source.id)
        let records = journal.state.records.values.filter { $0.poolID == id }
        let targets = records.map(\.target)
        if let endpoint {
            guard rotationChecks[id] != .distantFuture else { throw CodexIssue.mainInterrupted }
            guard fresh != nil else { throw CodexIssue.quota }
            let rows: [LiveThread]
            if main {
                rows = try await accounts.observeMain(current, usage: journal.state.usageCursors)
                guard Desktop.mainEndpoint() == endpoint else { throw CodexIssue.mainControl }
            } else {
                guard endpoint.instance.uuidString == binding.host, endpoint.belongs(to: pool) else { throw CodexIssue.ownership }
                rows = try await accounts.observe(current, receipts: [:], usage: journal.state.usageCursors, tracked: Set(targets))
                guard Desktop.running(source.id) == endpoint else { throw CodexIssue.ownership }
            }
            guard journal.state.guards[id] == binding, epoch == connectionEpoch else { throw PoolIssue.outdated }
            try reconcile(rows, account: current, instance: main ? nil : endpoint.instance, main: main ? binding : nil)
            _ = await rotateGuard(pool, source: current, endpoint: main ? nil : endpoint, threads: rows, manualRecovery: true)
            return true
        }

        // A disconnected client cannot attest to an active turn. Only replay a
        // recorded terminal quota failure after verifying its exact turn on the destination.
        guard let next = try await verifiedGuardCandidates(in: id, replacing: source.id, manualRecovery: true).first else {
            let note = "额度 ≤ 2%，同池暂无可用且额度超过 2% 的空闲账号。"
            rotationNotes[id] = note
            flash(note, for: 10)
            return true
        }
        func validate() throws {
            try Task.checkCancellation()
            guard online, epoch == connectionEpoch, journal.state.guards[id] == binding,
                  book.pool(id) == pool, !activeAPIs.contains(id),
                  let member = guardMembers(in: id).first(where: { $0.id == next.id && $0.account == next.account && $0.owner == next.owner }),
                  let quota = member.current(at: Date()), !quota.lowForGuard, quota.usable(at: Date(), for: next.account)
            else { throw PoolIssue.outdated }
        }
        try validate()
        guard records.allSatisfy({ record in
            guard record.failure?.intent == nil else { return false }
            switch record.status {
            case .disconnected, .waiting, .missingProof, .cancelled, .completed, .ended, .observing: return true
            default: return false
            }
        }),
            rotationChecks[id] != .distantFuture else { throw CodexIssue.mainChanged }
        let failed = records.compactMap { record -> Observation? in
            guard let failure = record.failure else { return nil }
            return Observation(target: record.target, turn: failure.turn,
                activity: .exhausted(willRetry: false, terminal: true), time: Date())
        }
        if !main, !targets.isEmpty, try await !accounts.canRestore(next, targets: targets, guardIndex: pool.environmentID) {
            throw CodexIssue.ownership
        }
        try validate()
        guard (main ? Desktop.mainEndpoint() : Desktop.running(source.id)) == nil,
              Desktop.running(next.id) == nil else { throw CodexIssue.ownership }
        try validate()
        _ = try journal.state.checkRotationClaims(failed, binding: binding)
        var draft: MainDraft?
        let destination: Endpoint
        if main {
            guard Desktop.mainEndpoint() == nil, Desktop.running(next.id) == nil else { throw CodexIssue.ownership }
            let expectedApplication = try mainApplicationForLaunch()
            try await accounts.switchMain(to: next, controlled: true, expected: nil, expectedApplication: expectedApplication,
                beforeClose: { [self] in
                    draft = Desktop.captureDraft(endpoint: nil, threads: targets.map(\.thread))
                    retainDraft(draft)
                }, validate: validate)
            guard let current = Desktop.mainEndpoint() else { throw CodexIssue.mainControl }
            destination = current
        } else {
            guard Desktop.running(source.id) == nil, Desktop.running(next.id) == nil,
                  let instance = try await guardEndpoint(for: next, in: id, epoch: epoch, allowExisting: false),
                  instance.belongs(to: pool) else { throw CodexIssue.ownership }
            destination = instance
        }
        try await finishRotation(binding, pool: pool, epoch: epoch, to: next, destination: destination,
                                 targets: targets, pending: failed, draft: draft, manual: true)
        return true
    }
}

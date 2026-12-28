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
        guard !demo, let binding = journal.state.guards[id], binding.accountID == source.id,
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
                  endpoint == nil ? Desktop.mainEndpoint() != nil : Desktop.running(source.id) == endpoint,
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
        rotationChecks[id] = reading.checked
        note("额度 ≤ 2%，正在核对同池备用账号")
        var interrupting = false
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
            try await Desktop.synchronizeTools(from: source.id, to: next.id)
            try validate()
            note("正在停止当前回合并切换至 " + next.displayName)
            func markAttempt() {
                interrupting = true
                rotationChecks[id] = .distantFuture
            }
            try await accounts.stopForRotation(events, source: source, endpoint: endpoint,
                                               beforeInterrupt: markAttempt, validate: validate)
            try validate()
            markAttempt()
            let draft = Desktop.captureDraft(endpoint: endpoint ?? Desktop.mainEndpoint(), threads: targets.map(\.thread))
            retainDraft(draft)
            let renderer: Endpoint?
            let host: String
            if endpoint == nil {
                guard Desktop.running(next.id) == nil else { throw CodexIssue.ownership }
                try await Desktop.restartMain(accountID: next.id)
                try validate()
                renderer = Desktop.mainEndpoint()
                if pending.isEmpty { try await accounts.verifyMainAccount(next) }
                else { try await accounts.resumeMain(pending, to: next, validate: validate) }
                host = PrivateFiles.fingerprint("local", next.owner)
            } else {
                guard let destination = try await guardEndpoint(for: next, in: id, epoch: epoch, allowExisting: false),
                      destination.poolID == id, destination.environmentID == pool.environmentID else { throw CodexIssue.ownership }
                try validate()
                renderer = destination
                if !pending.isEmpty {
                    try await accounts.continueGuard(pending, profile: next, endpoint: destination, validate: validate)
                }
                host = destination.instance.uuidString
            }
            try validate()
            try applyHandoff(pool: id, from: migration, to: next, host: host)
            if endpoint != nil { window = next.id; windowPoolID = id }
            rotationChecks[id] = nil
            rotationNotes[id] = nil
            pendingWake = true
            flash("已切换至 " + next.displayName + (pending.isEmpty ? "" : "，原任务已继续"), for: 10)
            await returnToDraft(draft, destination: renderer, account: endpoint == nil ? nil : next.id)
            return true
        } catch {
            if interrupting {
                note("未确认全部任务已继续，请核对窗口和输入队列，避免重复发送。")
                notify(.uncertain, event: "rotation-uncertain-\(rotationChecks[id]?.timeIntervalSince1970 ?? 0)")
            } else {
                note("额度 ≤ 2%，请检查备用账号、会话和输入队列，未中断任务。")
                notify(.exhausted, event: "rotation-failed-\(pending.map { $0.turn }.sorted().joined(separator: ","))")
            }
            return false
        }
    }

    func applyHandoff(pool: UUID, from targets: [Target], to next: Profile, host: String) throws {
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
            guard migrated.values.allSatisfy({ state.records[$0.id] == nil }) else { throw CodexIssue.ownership }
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

    func openIsolatedWindow(_ profile: Profile, poolID: UUID?, background: Bool = false, managed: Bool = false) async throws -> Endpoint {
        guard openingIsolatedIDs.insert(profile.id).inserted else { throw StorageError.busy }
        defer { openingIsolatedIDs.remove(profile.id) }
        return try await Desktop.open(
            profile, poolID: poolID, environmentID: poolID.flatMap { book.pool($0)?.environmentID },
            background: background, managed: managed)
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
            let app = try Installation().app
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
            let targets = windowTargets()
            let candidates = targets.filter { $0.value == profile.id }
            if let pid = candidates.first?.key, let target = NSRunningApplication(processIdentifier: pid) {
                guard target.bundleURL?.standardizedFileURL == app.standardizedFileURL, target.activate(options: []) else { throw CodexIssue.ownership }
            } else {
                guard NSRunningApplication.runningApplications(withBundleIdentifier: Installation.bundleID).isEmpty
                else { throw CodexIssue.ownership }
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                _ = try await NSWorkspace.shared.openApplication(at: app, configuration: config)
            }
        } else {
            guard profile.source == nil else { throw CodexIssue.ownership }
            if Desktop.running(profile.id) != nil {
                try Desktop.activate(profile.id)
            } else {
                _ = try await openIsolatedWindow(profile, poolID: profile.poolID)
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
        if others.count == 1, let id = mainGuard?.accountID, openingIsolatedIDs.isEmpty {
            result[others[0].processIdentifier] = id
            return result
        }
        let linked = book.accounts.filter {
            $0.source == .linkedCodex && !$0.needsLogin && !$0.readFailed
                && $0.history.last?.account == $0.account
                && now.timeIntervalSince($0.history.last?.checked ?? .distantPast) <= 310
        }
        if others.count == 1, linked.count == 1, openingIsolatedIDs.isEmpty,
           let path = others[0].bundleURL?.standardizedFileURL.path,
           ["/Applications/ChatGPT.app", "/Applications/Codex.app"].contains(path) {
            result[others[0].processIdentifier] = linked[0].id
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
        try await Desktop.synchronizeTools(from: source.id, to: next.id)
        try validate()
        let host: String
        if main {
            guard Desktop.mainEndpoint() == nil, Desktop.running(next.id) == nil else { throw CodexIssue.ownership }
            let draft = Desktop.captureDraft(endpoint: nil, threads: targets.map(\.thread))
            retainDraft(draft)
            try await Desktop.restartMain(accountID: next.id)
            try await accounts.verifyMainAccount(next)
            try validate()
            if !failed.isEmpty {
                rotationChecks[id] = .distantFuture
                try await accounts.resumeMain(failed, to: next, validate: validate)
            }
            host = PrivateFiles.fingerprint("local", next.owner)
            try validate()
            try applyHandoff(pool: id, from: targets, to: next, host: host)
            await returnToDraft(draft, destination: Desktop.mainEndpoint())
        } else {
            guard Desktop.running(source.id) == nil, Desktop.running(next.id) == nil,
                  let destination = try await guardEndpoint(for: next, in: id, epoch: epoch, allowExisting: false),
                  destination.belongs(to: pool) else { throw CodexIssue.ownership }
            try validate()
            if !failed.isEmpty {
                rotationChecks[id] = .distantFuture
                try await accounts.continueGuard(failed, profile: next, endpoint: destination, validate: validate)
            }
            host = destination.instance.uuidString
            try validate()
            try applyHandoff(pool: id, from: targets, to: next, host: host)
            window = next.id
            windowPoolID = id
        }
        rotationChecks[id] = nil
        rotationNotes[id] = nil
        pendingWake = true
        flash("已切换至 " + next.displayName + (failed.isEmpty ? "，请核对原会话" : "，已继续额度中断的任务"))
        return true
    }
}

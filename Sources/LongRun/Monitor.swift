import Foundation
import LongRunCore
import LongRunCodex
import AppKit

extension PanelModel {
    private func refreshIndex(for profile: Profile, epoch: UUID) throws -> Int {
        try Task.checkCancellation()
        guard online, epoch == connectionEpoch else { throw CodexIssue.disconnected }
        guard let index = book.accounts.firstIndex(where: {
            $0.id == profile.id && $0.source == profile.source && $0.owner == profile.owner && $0.account == profile.account
        }) else { throw PoolIssue.outdated }
        return index
    }

    func readAccount(_ profile: Profile, requireModel: Bool = false) async throws {
        guard online else { throw CodexIssue.disconnected }
        let epoch = connectionEpoch
        guard refreshingQuotaIDs.insert(profile.id).inserted else { throw StorageError.busy }
        defer { refreshingQuotaIDs.remove(profile.id) }
        let result: (reading: Reading, email: String?)
        do {
            result = try await accounts.refresh(profile, model: requireModel || modelUnavailableIDs.contains(profile.id))
        } catch StorageError.unsafePath {
            // A missing or unsafe isolated home disqualifies only this account.
            // Never create or repair it as a side effect of checking quota.
            try recordReadFailure(CodexIssue.isolated, for: profile, epoch: epoch, at: Date())
            throw CodexIssue.isolated
        } catch {
            if error is CancellationError || error is StorageError { throw error }
            try recordReadFailure(error, for: profile, epoch: epoch, at: Date())
            throw error
        }
        try recordReading(result.reading, email: result.email, for: profile, epoch: epoch, at: Date())
    }

    func recordReading(_ reading: Reading, email: String?, for profile: Profile, epoch: UUID, at time: Date) throws {
        let index = try refreshIndex(for: profile, epoch: epoch)
        guard reading.account == profile.account, reading.fresh(at: time),
            reading.checked >= (book.accounts[index].history.last?.checked ?? .distantPast)
        else {
            try recordReadFailure(CodexIssue.quota, for: profile, epoch: epoch, at: time)
            throw CodexIssue.quota
        }
        // Publish the new clock first so SwiftUI never sees a sample dated in the future.
        now = time
        try commit { book in
            if let email {
                book.accounts[index].emailDigest = PrivateFiles.fingerprint(email.lowercased())
                book.accounts[index].updateContact(email)
            }
            book.accounts[index].history.append(reading)
            book.accounts[index].needsLogin = false
            book.accounts[index].readFailed = false
        }
        modelUnavailableIDs.remove(profile.id)
        quotaSchedule.clear(profile.id)
        if let pool = book.accounts[index].poolID, journal.state.guards[pool]?.accountID == profile.id,
            !reading.lowForGuard, reading.usable(at: time, for: profile.account) {
            rotationChecks[pool] = nil
            if journal.state.guards[pool]?.isMonitor != true { rotationNotes[pool] = nil }
        }
    }

    func recordReadFailure(_ error: Error, for profile: Profile, epoch: UUID, at time: Date) throws {
        let index = try refreshIndex(for: profile, epoch: epoch)
        let issue = error as? CodexIssue
        let badIdentity = issue == .login || issue == .identity || issue == .localLogin
        now = time
        try commit { book in
            book.accounts[index].readFailed = true
            if badIdentity { book.accounts[index].needsLogin = true }
        }
        if badIdentity {
            modelUnavailableIDs.remove(profile.id)
            quotaSchedule.clear(profile.id)
            try pause(profile.id, changed: true)
            if !profile.needsLogin,
                let target = conversations.first(where: { $0.target.environment == .isolated(profile.id) })?.target
            {
                notify?(.login, target)
            }
        } else {
            if issue == .model { modelUnavailableIDs.insert(profile.id) }
            quotaSchedule.failed(profile.id, at: time)
        }
    }

    var quotaRefreshCandidates: [Profile] { book.accounts.filter(\.canRefreshQuota) }

    func refreshAccounts() {
        guard online, busy == nil, !syncingAccounts else { return }
        let ids = quotaRefreshCandidates.map(\.id).filter { !refreshingQuotaIDs.contains($0) }
        guard !ids.isEmpty else { return }
        let epoch = connectionEpoch
        syncingAccounts = true
        Task { [self] in
            defer { syncingAccounts = false; didChange?() }
            if demo {
                await refreshDemoQuotas(ids, epoch: epoch)
                return
            }
            for id in ids {
                guard online, busy == nil, !Task.isCancelled, epoch == connectionEpoch else { return }
                guard !refreshingQuotaIDs.contains(id),
                    let profile = quotaRefreshCandidates.first(where: { $0.id == id })
                else { continue }
                await pollAccountQuota(profile)
            }
        }
    }

    private func refreshDemoQuotas(_ ids: [UUID], epoch: UUID) async {
        guard epoch == connectionEpoch else { return }
        refreshingQuotaIDs.formUnion(ids)
        defer { refreshingQuotaIDs.subtract(ids) }
        do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
        guard epoch == connectionEpoch else { return }
        let time = now
        for profile in quotaRefreshCandidates where ids.contains(profile.id) {
            guard let sample = profile.displayedReading(at: now) else { continue }
            let reading = Reading(account: sample.account, checked: time, windows: sample.windows,
                allowed: sample.allowed, shared: sample.shared, resetCredits: sample.resetCredits, plan: sample.plan)
            guard reading.fresh(at: time) else { continue }
            try? recordReading(reading, email: nil, for: profile, epoch: epoch, at: time)
        }
    }

    private func pollAccountQuota(_ profile: Profile) async {
        do {
            try await readAccount(profile)
        } catch let error as StorageError {
            quotaSchedule.failed(profile.id, at: Date())
            if case .busy = error { return }
            failure(error)
        } catch {
            // The read records its outcome and schedules any retry.
        }
    }

    func pause(_ id: UUID, changed: Bool) throws {
        guardCandidates = []
        let affected = conversations.filter { $0.target.environment == .isolated(id) }
        guard !affected.isEmpty else { return }
        try journal.update { draft in
            for task in affected { draft.pause(task.id, changed: changed) }
        }
        for i in conversations.indices where conversations[i].target.environment == .isolated(id) {
            conversations[i].status = journal.state.records[conversations[i].id]?.status ?? .disconnected
        }
        didChange?()
    }

    func reconnected() async {
        online = true
        connectionEpoch = UUID()
        pendingWake = true
        await tick(force: true)
    }

    func offline() {
        guard !demo else { return }
        online = false
        applyLocal([], targets: localTargets)
        connectionEpoch = UUID()
        for index in book.accounts.indices { book.accounts[index].readFailed = true }
        for profile in book.accounts {
            do { try pause(profile.id, changed: false) } catch { failure(error) }
        }
    }

    private func nextRead(_ profile: Profile, at time: Date) -> Date? {
        let waiting = conversations.contains { task in
            guard task.target.environment == .isolated(profile.id),
                  case .waiting(let date?) = task.status else { return false }
            return date <= time
        }
        let guarded = journal.state.guards.values.contains { $0.accountID == profile.id }
        return quotaSchedule.nextCheck(for: profile, at: time, waiting: waiting, guarded: guarded)
    }

    func tickInterval(active: Bool, at time: Date) -> TimeInterval {
        let interval: TimeInterval = active ? 8 : 60
        guard online, busy == nil, !updating else { return interval }
        if pendingWake { return 1 }
        let due = book.accounts.compactMap { nextRead($0, at: time) }.min() ?? .distantFuture
        return max(1, min(interval, due.timeIntervalSince(time)))
    }

    func tick(force: Bool = false) async {
        guard !demo && online else { return }
        if force { pendingWake = true }
        guard !updating, busy == nil else { return }
        let epoch = connectionEpoch
        let urgent = pendingWake
        pendingWake = false
        updating = true
        defer { updating = false; updateForeground(); didChange?() }
        now = Date()
        if journal.state.needsWindowHistoryImport, !book.accounts.isEmpty {
            let profiles = journal.state.canImportWindowHistory ? book.accounts : []
            let time = now
            let samples = await Task.detached(priority: .utility) { SavedUsage.read(profiles, at: time) }.value
            guard !Task.isCancelled, epoch == connectionEpoch else { return }
            do { try journal.update { $0.importWindowHistory(samples) } } catch { failure(error) }
        }
        await discoverMain(force: urgent)
        guard online, epoch == connectionEpoch, busy == nil else { return }
        if let id = window, Desktop.running(id) == nil {
            do { try pause(id, changed: false) } catch { failure(error) }
            window = nil
            windowPoolID = nil
        }
        if window == nil {
            for profile in observationOrder {
                if let e = Desktop.running(profile.id) { window = profile.id; windowPoolID = e.poolID; break }
            }
        }
        // Check guarded accounts before background catalog refreshes. Once
        // a low reading is known, do not wait behind unrelated accounts.
        let bound = Set(journal.state.guards.values.compactMap(\.accountID))
        func poll(_ profile: Profile) async -> Bool {
            guard !syncingAccounts || bound.contains(profile.id) else { return false }
            guard !refreshingQuotaIDs.contains(profile.id), let due = nextRead(profile, at: Date()),
                  urgent || due <= Date(), busy == nil, !Task.isCancelled, online, epoch == connectionEpoch else { return false }
            await pollAccountQuota(profile)
            return true
        }
        func checkWindow(_ account: Profile) async -> Bool {
            guard busy == nil, online, epoch == connectionEpoch, !Task.isCancelled,
                let endpoint = Desktop.running(account.id), !endpoint.isNative, !account.needsLogin
            else { return false }
            do {
                if try await observeCodex(account, endpoint: endpoint, epoch: epoch) {
                    return true
                }
            } catch {
                do { try pause(account.id, changed: (error as? CodexIssue) == .identity) } catch { failure(error) }
                if bound.contains(account.id), let pool = account.poolID, account.current(at: Date())?.lowForGuard == true {
                    rotationNotes[pool] = "额度 ≤ 2%，暂时无法核实独立窗口的实时会话。"
                }
                if force && bound.contains(account.id) && !(error is StorageError) {
                    flash("无法核实任务窗口中的对话，已暂停自动操作。")
                }
            }
            return false
        }
        var checked = Set<UUID>()
        let priority = book.accounts.filter { bound.contains($0.id) }.sorted {
            ($0.history.last?.limiting?.remaining ?? 100) < ($1.history.last?.limiting?.remaining ?? 100)
        }
        for profile in priority {
            _ = await poll(profile)
            guard busy == nil, online, epoch == connectionEpoch, !Task.isCancelled else { return }
            now = Date()
            guard let latest = book.accounts.first(where: { $0.id == profile.id }), let reading = latest.current(at: now)
            else { continue }
            if !reading.lowForGuard {
                if let value = reading.limiting?.remaining, value <= 10 { await prepareSpare(for: latest, epoch: epoch) }
                continue
            }
            checked.insert(latest.id)
            if mainGuard?.accountID == latest.id {
                await observeLocal(epoch: epoch)
                if mainGuard?.accountID != latest.id { return }
            } else if await checkWindow(latest) { return }
        }
        now = Date()
        guard busy == nil, online, epoch == connectionEpoch else { return }
        if mainGuard?.accountID.map(checked.contains) != true { await observeLocal(epoch: epoch) }
        guard online, epoch == connectionEpoch else { return }
        for account in observationOrder where !checked.contains(account.id) {
            if await checkWindow(account) { return }
        }
        // A slow observation can outlast the one-second guard interval. Allow
        // one due background read per pass even when that deadline has passed.
        let time = Date()
        let deadline = book.accounts.filter { bound.contains($0.id) }.compactMap { nextRead($0, at: time) }.min()
        for profile in book.accounts where !bound.contains(profile.id) {
            if await poll(profile), let deadline, Date() >= deadline { break }
        }
    }

    // Preparation is read-only. Eligibility is checked again immediately
    // before rotation, even when the preliminary probe succeeded.
    private func prepareSpare(for source: Profile, epoch: UUID) async {
        guard let pool = source.poolID, let binding = journal.state.guards[pool], !binding.isMonitor,
              binding.accountID == source.id, !remoteOperations.contains(pool), !syncingAccounts,
              (nextPreparation[pool] ?? .distantPast) <= Date(), preparingSpare.insert(pool).inserted else { return }
        defer { preparingSpare.remove(pool) }
        nextPreparation[pool] = Date().addingTimeInterval(120)
        let spare = try? await verifiedGuardCandidates(in: pool, replacing: source.id).first
        guard online, connectionEpoch == epoch, journal.state.guards[pool] == binding, busy == nil else { return }
        if spare == nil { rotationNotes[pool] = "额度 ≤ 10%，同池暂无已核实的备用账号。" }
    }

    private func observeCodex(_ account: Profile, endpoint: Endpoint, epoch: UUID) async throws -> Bool {
        let accountID = account.id
        let pending = journal.state.records.compactMapValues { $0.failure?.intent }
        guard let launched = endpoint.launched else { throw CodexIssue.ownership }
        let tracked = Set(journal.state.records.values.compactMap { record in
            record.poolID != nil && record.target.environment == .isolated(accountID)
                && record.target.host == endpoint.instance.uuidString ? record.target : nil
        })
        let list = try await accounts.observe(account, receipts: pending, usage: journal.state.usageCursors, tracked: tracked)
        guard online, epoch == connectionEpoch, Desktop.running(accountID) == endpoint,
            let latest = book.accounts.first(where: { $0.id == accountID }), !latest.needsLogin
        else { return false }
        try reconcile(list, account: latest, instance: endpoint.instance, launched: launched)
        guard let pool = book.pool(latest.poolID), endpoint.poolID == pool.id,
              endpoint.environmentID == pool.environmentID, journal.state.guards[pool.id]?.host == endpoint.instance.uuidString
        else { return false }
        return await rotateGuard(pool, source: latest, endpoint: endpoint, threads: list)
    }

    func reconcile(_ threads: [LiveThread], account: Profile, instance: UUID?, main: CodexGuard? = nil,
                   launched: Date? = nil) throws {
        let environment: Target.Environment = main == nil ? .isolated(account.id) : .daily
        guard let host = main?.host ?? instance?.uuidString else { throw CodexIssue.ownership }
        guard threads.allSatisfy({ thread in
                let target = thread.observation.target
                return target.environment == environment && target.host == host
                    && target.account == account.account && target.identified
            })
        else { throw CodexIssue.ownership }
        if let main {
            guard mainGuard == main, main.accountID == account.id else { throw CodexIssue.ownership }
        } else if !demo {
            let expectedEnvironment = account.poolID.flatMap { book.pool($0)?.environmentID }
            guard let endpoint = Desktop.running(account.id),
                endpoint.poolID == nil || endpoint.poolID == account.poolID,
                endpoint.environmentID == nil || endpoint.environmentID == expectedEnvironment
            else { throw CodexIssue.ownership }
        }
        var reminders = [(Notice, Target)]()
        var updated = conversations
        let ids = Set(threads.map(\.observation.target.id))
        let time = Date()
        let reading = account.current(at: time)
        // Editing a pool never transfers a running window to a new one.
        let active = account.poolID
        let codexGuard = active.flatMap { journal.state.guards[$0] }
        if main != nil || window == account.id || demo {
            guardCandidates = codexGuard == nil ? threads.compactMap { thread in
                let target = thread.observation.target
                guard !thread.usageOnly, journal.state.records[target.id] == nil else { return nil }
                return Conversation(target: target, title: thread.title, status: .observing, project: thread.project, recent: thread.recent)
            } : []
        }
        let key = active?.uuidString ?? account.account
        let scope: TaskScope = active.map(TaskScope.pool) ?? .single(account.id)
        let resources = scope.availability(in: active.map { guardMembers(in: $0) } ?? [account], at: time)
        try journal.update { state in
            for i in updated.indices
            where updated[i].target.environment == environment && !ids.contains(updated[i].id) {
                state.pause(updated[i].id)
                updated[i].status = state.records[updated[i].id]?.status ?? .disconnected
            }
            if resources == .available {
                _ = state.markExhaustion(scope: key, allExhausted: false)
            }
            if let active, let binding = state.guards[active] {
                for thread in threads where !thread.usageOnly {
                    let target = thread.observation.target
                    guard state.records[target.id] == nil,
                        binding.environment == target.environment,
                        binding.host == target.host,
                        binding.account == target.account
                    else { continue }
                    try? state.attach(target, to: active, at: time)
                }
            }
            for thread in threads {
                let event = thread.observation
                let target = event.target
                guard !thread.usageOnly, var record = state.records[target.id] else {
                    if let launched {
                        state.measureWindow(event, launched: launched, created: thread.created,
                                            queried: thread.usageQueried, total: thread.totalTokens)
                    }
                    continue
                }
                if let active, activeAPIs.contains(active) { continue }
                let previous = record.status
                record.observe(event)
                record.clearStaleCheck(at: time)
                if case .waiting = record.status, let reading, !(codexGuard != nil && reading.lowForGuard) {
                    // This adapter deliberately supplies no compare-and-start token.
                    // It can display waiting resources but cannot authorize an automatic send.
                    let safe = Observation(
                        target: target, turn: event.turn, activity: event.activity,
                        time: event.time, input: event.input, completedAt: event.completedAt)
                    _ = record.prepare(safe, reading: reading, now: time)
                }
                state.records[target.id] = record
                state.measure(
                    event, previous: previous, created: thread.created,
                    queried: thread.usageQueried, total: thread.totalTokens)
                var note: String?
                var notice: Notice?
                switch record.status {
                case .waiting:
                    if resources == .exhausted,
                        state.markExhaustion(scope: key, allExhausted: true)
                    {
                        reminders.append((.exhausted, target))
                    }
                    note = "额度恢复后仍需在原窗口确认继续。"
                case .missingProof: notice = .manual
                case .uncertain: notice = .uncertain
                case .approval: notice = .approval
                case .answer: notice = .answer
                case .completed: notice = .completed
                case .activeUnverified: note = "无法区分执行与定时等待"
                default: break
                }
                if let notice,
                    state.notifyOnce(
                        notice, target: target,
                        event: notice == .completed ? record.lastCompletion ?? "" : event.turn)
                {
                    reminders.append((notice, target))
                }
                let item = Conversation(
                    target: target, title: thread.title, status: record.status,
                    note: note, resumed: record.lastConfirmed, project: thread.project, recent: thread.recent)
                if let i = updated.firstIndex(where: { $0.id == item.id }) {
                    updated[i] = item
                } else {
                    updated.append(item)
                }
            }
        }
        conversations = updated
        for (notice, target) in reminders { notify?(notice, target) }
    }
}

extension PanelModel {
    var localTargets: [Target] {
        conversations.map(\.target).filter { $0.environment == .daily }
    }

    func observeLocal(epoch: UUID) async {
        if let binding = mainGuard, let id = binding.accountID,
           let profile = guardMembers(in: binding.poolID).first(where: { $0.id == id }) {
            await observeMainGuard(binding, profile: profile, epoch: epoch)
            return
        }
        let targets = localTargets
        guard !targets.isEmpty, online, connectionEpoch == epoch else { return }
        let page = try? await accounts.recentThreads(watching: targets, usage: journal.state.usageCursors)
        guard online, connectionEpoch == epoch, !Task.isCancelled else { return }
        applyLocal(page?.0 ?? [], targets: targets)
    }

    func applyLocal(_ rows: [RecentThread], targets: [Target]) {
        guard !targets.isEmpty else { return }
        do {
            try journal.update { state in
                for target in targets {
                    guard var record = state.records[target.id] else { continue }
                    guard let row = rows.first(where: { $0.target == target }),
                          let sample = row.observation else { state.pause(target.id); continue }
                    let prior = record.status
                    record.observe(sample)
                    state.records[target.id] = record
                    state.measure(sample, previous: prior, created: row.created, queried: row.usageQueried, total: row.totalTokens)
                }
            }
            for i in conversations.indices where targets.contains(conversations[i].target) {
                let target = conversations[i].target
                let status = journal.state.records[target.id]?.status ?? .disconnected
                if let row = rows.first(where: { $0.target == target }) {
                    conversations[i] = Conversation(target: target, title: row.title, status: status,
                                                    project: row.project, recent: row.recent)
                } else { conversations[i].status = status }
            }
        } catch { failure(error) }
    }
}

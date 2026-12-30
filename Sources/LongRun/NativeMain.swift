import AppKit
import LongRunCodex
import LongRunCore

extension PanelModel {
    func canSelectMain(_ profile: Profile) -> Bool {
        guard profile.source == nil, !profile.needsLogin, !launchingAccountIDs.contains(profile.id),
              !openingIsolatedIDs.contains(profile.id), demo || Desktop.running(profile.id) == nil,
              profile.poolID.flatMap({ book.pool($0)?.mode }) != .api else { return false }
        if let binding = mainGuard {
            return binding.accountID != profile.id && profile.poolID == binding.poolID
                && !remoteOperations.contains(binding.poolID)
        }
        return !journal.state.guards.values.contains { $0.accountID == profile.id }
    }

    /// A local launch goes straight to the verified desktop. Capture the
    /// expected process before any work that may suspend or change the login.
    func mainApplicationForLaunch() throws -> NSRunningApplication? {
        guard !demo, !snapshot else { throw CodexIssue.ownership }
        return try Desktop.mainApplication()
    }

    func discoverMain(force: Bool = false) async {
        guard !demo, !snapshot, !book.accounts.isEmpty, busy == nil, !accountsChanging,
              let app = try? Desktop.mainApplication(), let start = app.launchDate else {
            recognizedMain = nil
            return
        }
        if !force, let known = recognizedMain, known.pid == app.processIdentifier, known.start == start,
           Date().timeIntervalSince(known.checked) < 60 { return }
        let epoch = connectionEpoch
        let member = try? await accounts.mainMember(book.accounts)
        guard !Task.isCancelled, busy == nil, online, connectionEpoch == epoch,
              !app.isTerminated, (try? Desktop.mainApplication()) == app else { return }
        recognizedMain = (app.processIdentifier, start, member?.id, Date())
        if let binding = mainGuard, binding.isMonitor {
            rotationNotes[binding.poolID] = member?.id == binding.accountID ? nil : "主窗口账号已变化或暂时无法核对，仅显示池内账号额度。"
        }
    }

    var accountsChanging: Bool { !openingIsolatedIDs.isEmpty || !launchingAccountIDs.isEmpty }

    var selectingUnguardedTurns: Bool {
        current == .scope && selectedMainCodex && mainCandidate != nil && changingMain == nil && !mainTurns.isEmpty
    }

    func switchMainManually(_ profile: Profile) {
        guard busy == nil, canSelectMain(profile) else { return }
        let selected: [MainTurn]?
        if selectingUnguardedTurns {
            guard mainGuard == nil, profile.id == mainCandidate, selectedTurns == Set(mainTurns.map(\.id)) else { return }
            selected = mainTurns
        } else {
            guard current == .home else { return }
            selected = nil
        }
        if demo {
            foregroundAccount = profile.id
            flash("已模拟切换主窗口账号")
            return
        }
        let binding = mainGuard
        let epoch = connectionEpoch
        perform("正在核对主窗口账号") { [self] in
            while updating { try await Task.sleep(for: .milliseconds(50)) }
            try await readAccount(profile, requireModel: true)
            guard let choice = book.accounts.first(where: { $0.id == profile.id }), canSelectMain(choice),
                  binding == mainGuard, choice.account == profile.account, choice.owner == profile.owner
            else { throw PoolIssue.outdated }
            let endpoint = Desktop.mainEndpoint()
            let app = try mainApplicationForLaunch()
            if binding == nil, app != nil, try await accounts.mainMember([choice]) != nil {
                try await Desktop.showMain()
                if selected != nil { home() }
                flash("主窗口已在使用该账号")
                return
            }
            let turns = try await endpoint == nil ? [] : accounts.runningMainTurns()
            @MainActor func validate() throws {
                guard online, connectionEpoch == epoch, mainGuard == binding, canSelectMain(choice),
                      selected == nil ? current == .home : (selectingUnguardedTurns && mainCandidate == choice.id),
                      book.accounts.contains(where: {
                          $0.id == choice.id && $0.owner == choice.owner && $0.account == choice.account &&
                          $0.poolID == choice.poolID && $0.source == nil && !$0.needsLogin
                      })
                else { throw PoolIssue.outdated }
            }
            try validate()
            guard try Desktop.mainApplication() == app, Desktop.mainEndpoint() == endpoint else { throw CodexIssue.mainChanged }
            if let selected {
                guard selected == turns else { throw CodexIssue.mainChanged }
            } else if chooseMainTurns(turns, for: choice, binding: binding) { return }
            busy = "正在切换主窗口账号"
            var draft: MainDraft?
            let controlled = binding?.isMonitor == false
            try await accounts.switchMain(to: choice, controlled: controlled, expected: endpoint, expectedApplication: app,
                beforeClose: { [self] in
                    draft = Desktop.captureDraft(endpoint: endpoint, threads: turns.map(\.id), manualMain: true)
                    retainDraft(draft)
                    if !turns.isEmpty { try await accounts.interruptMain(turns, validate: validate) }
                }, validate: validate)
            let renderer = Desktop.mainEndpoint()
            if let binding {
                guard mainGuard == binding, !controlled || renderer != nil else { throw CodexIssue.mainChanged }
                try recordMainSwitch(binding, to: choice)
            }
            recognizedMain = nil
            pendingWake = true
            if selected != nil { home() }
            if draft == nil { Desktop.reopenConversation(turns.first?.id) }
            flash("已切换主窗口至 " + choice.displayName)
            await returnToDraft(draft, destination: renderer)
        }
    }

    /// Prefer an existing user's own window. Only a verified member of this
    /// exact pool may be bound. Native history is never authority to write.
    func beginMainObservation(pool: UUID, epoch: UUID) async throws -> Bool {
        guard let app = try Desktop.mainApplication() else { return false }
        let endpoint = Desktop.mainEndpoint()
        let members = mainObservationMembers(in: pool)
        guard let current = try await accounts.mainMember(members) else { return false }
        guard busy != nil, online, epoch == connectionEpoch, mainGuard == nil, selectedMainCodex,
              current.id != changingMain?.accountID, self.current == .scope, pool == selectedPoolID,
              guardPools.contains(where: { $0.id == pool }), mainObservationMembers(in: pool).contains(where: { $0.id == current.id && $0.source == current.source }),
              try Desktop.mainApplication() == app, Desktop.mainEndpoint() == endpoint,
              !app.isTerminated, let start = app.launchDate else { throw PoolIssue.outdated }
        let monitoring = endpoint == nil || current.source == .linkedCodex
        try journal.update {
            try $0.bindCodex(pool: pool, environmentID: book.pool(pool)?.environmentID, environment: .daily,
                             host: PrivateFiles.fingerprint("local", current.owner), account: current.account,
                             accountID: current.id, at: grantTime, monitorOnly: monitoring)
        }
        resetRotation(pool)
        recognizedMain = (app.processIdentifier, start, current.id, Date())
        mainTurns = []
        selectedTurns = []
        selectedMainCodex = false
        selectedPoolID = nil
        mainCandidate = nil
        home()
        page = .tasks
        pendingWake = true
        if current.source == .linkedCodex {
            flash("已开始只读额度监控，启用续跑需先完成网页授权。")
        } else {
            flash(monitoring ? "已开始额度监控，主窗口保持运行。需要自动续跑时可单独启用。" : "已连接主窗口并开始守护")
        }
        return true
    }
}

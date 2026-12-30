import AppKit
import LongRunCodex
import LongRunCore

extension PanelModel {
    func showMainWindow() async throws {
        try await Desktop.showMain()
    }

    /// A chosen account already identifies the destination. Only live turns
    /// need a selection, so an idle client never opens a confirmation page.
    @discardableResult
    func chooseMainTurns(_ turns: [MainTurn], for profile: Profile, binding: CodexGuard?) -> Bool {
        guard !turns.isEmpty else { return false }
        changingMain = binding
        mainCandidate = profile.id
        selectedMainCodex = true
        selectedCodexID = nil
        pendingGuard = nil
        selectedPoolID = binding?.poolID
        mainTurns = turns
        selectedTurns = []
        mainTurnHint = nil
        detectedMainPool = nil
        push(.scope)
        return true
    }

    func recordMainSwitch(_ binding: CodexGuard, to choice: Profile) throws {
        guard mainGuard == binding, choice.poolID == binding.poolID else { throw PoolIssue.outdated }
        let pool = binding.poolID
        let targets = journal.state.records.values.filter { $0.poolID == pool }.map(\.target)
        try applyHandoff(pool: pool, from: targets, to: choice, host: PrivateFiles.fingerprint("local", choice.owner))
        resetRotation(pool)
    }

    func refreshMainTurns() {
        guard busy == nil, current == .scope, selectedMainCodex else { return }
        mainTurns = []
        selectedTurns = []
        mainTurnHint = nil
        detectedMainPool = nil
        if Desktop.mainEndpoint() == nil {
            mainTurnHint = "当前账号在所选池中时可直接监控额度，自动续跑可稍后启用。"
            return
        }
        perform("正在核对运行中的会话") { [self] in
            do {
                if changingMain == nil {
                    let member = try? await accounts.mainMember(book.accounts)
                    guard current == .scope, selectedMainCodex, changingMain == nil else { return }
                    detectedMainPool = member?.poolID
                    if let pool = detectedMainPool, guardPools.contains(where: { $0.id == pool }), selectedPoolID == nil {
                        selectedPoolID = pool
                    }
                }
                let rows = try await accounts.runningMainTurns(guardDiscovery: changingMain == nil && detectedMainPool != nil)
                guard current == .scope, selectedMainCodex else { return }
                mainTurns = rows
                if rows.isEmpty { mainTurnHint = "当前没有运行中的会话。" }
                else if changingMain == nil { mainTurnHint = "选择当前账号所在的资源池，可保持现有会话运行。" }
            } catch let issue as CodexIssue {
                mainTurnHint = issue.message
            }
        }
    }

    func startMainGuard(_ candidates: [Profile], pool: UUID, epoch: UUID) async throws {
        guard let first = candidates.first else { throw PoolIssue.unavailableAccounts }
        let prior = changingMain
        let endpoint = Desktop.mainEndpoint()
        let main = try mainApplicationForLaunch()
        let selected = mainTurns.filter { selectedTurns.contains($0.id) }
        guard selected.count == mainTurns.count, prior == mainGuard,
              mainCandidate == nil || mainCandidate == first.id else { throw CodexIssue.mainChanged }
        let controlled = prior?.isMonitor != true
        let knownThreads = selected.map(\.id) + journal.state.records.values
            .filter { $0.poolID == pool && $0.target.environment == .daily }.map { $0.target.thread }
        func validate() throws {
            try Task.checkCancellation()
            guard online, epoch == connectionEpoch, current == .scope, selectedPoolID == pool,
                  prior == mainGuard, selectedMainCodex, !remoteOperations.contains(pool),
                  guardPools.contains(where: { $0.id == pool }),
                  guardMembers(in: pool).contains(where: {
                      $0.id == first.id && $0.owner == first.owner && $0.account == first.account
                  }) else { throw PoolIssue.outdated }
        }
        try validate()
        var draft: MainDraft?
        busy = "正在准备主窗口"
        try await accounts.switchMain(to: first, controlled: controlled, expected: endpoint, expectedApplication: main,
            beforeClose: { [self] in
                draft = Desktop.captureDraft(endpoint: endpoint, threads: knownThreads, manualMain: true)
                retainDraft(draft)
                if !selected.isEmpty {
                    busy = "正在停止选中的回合"
                    try await accounts.interruptMain(selected, validate: validate)
                }
            }, validate: validate)
        let renderer = Desktop.mainEndpoint()
        // The login is already verified. Record the new owner before any
        // optional navigation. A failed thread/resume cannot undo the login.
        guard prior == mainGuard, !controlled || renderer != nil else { throw CodexIssue.mainChanged }
        let choice = first
        if let prior {
            try recordMainSwitch(prior, to: choice)
        } else {
            let host = PrivateFiles.fingerprint("local", choice.owner)
            try journal.update {
                try $0.bindCodex(pool: pool, environmentID: book.pool(pool)?.environmentID, environment: .daily,
                                 host: host, account: choice.account, accountID: choice.id, at: grantTime)
            }
        }
        changingMain = nil
        mainCandidate = nil
        recognizedMain = nil
        mainTurns = []
        selectedTurns = []
        resetRotation(pool)
        selectedMainCodex = false
        selectedPoolID = nil
        home()
        page = .tasks
        pendingWake = true
        if let main = try? Desktop.mainApplication(), !main.isActive { _ = main.activate(options: []) }
        let next = mainGuard
        func checkDestination() throws {
            try Task.checkCancellation()
            guard online, epoch == connectionEpoch, mainGuard == next, next?.accountID == choice.id,
                  Desktop.mainEndpoint() == renderer, !remoteOperations.contains(pool)
            else { throw CodexIssue.mainChanged }
        }
        do {
            try checkDestination()
            if controlled && !selected.isEmpty {
                busy = "正在重新打开主窗口会话"
                try await accounts.reopenMain(selected, to: choice, validate: checkDestination)
            }
            try checkDestination()
            if draft == nil { Desktop.reopenConversation(selected.first?.id) }
            flash(controlled ? "已使用 " + choice.displayName + " 守护 Codex 主窗口" : "已切换账号，继续监控额度")
            await returnToDraft(draft, destination: renderer)
        } catch {
            flash("已切换至 " + choice.displayName + "，未能确认原会话已打开。请在 Codex 检查，未自动发送消息。", for: 12)
        }
    }
}

extension PanelModel {
    func observeMainGuard(_ binding: CodexGuard, profile: Profile, epoch: UUID) async {
        let poolID = binding.poolID
        guard let pool = book.pool(poolID), !binding.isMonitor else { return }
        if Desktop.mainEndpoint() == nil {
            rotationNotes[poolID] = "主窗口已关闭或已脱离实时控制。可手动恢复，当前不会自动切换账号。"
        }
        @MainActor func valid() -> Bool {
            online && epoch == connectionEpoch && !Task.isCancelled && busy == nil &&
            mainGuard == binding && book.pool(poolID) == pool
        }
        let threads: [LiveThread]
        do {
            let urgent = profile.current(at: Date())?.lowForGuard == true
            threads = try await accounts.observeMain(profile, usage: urgent ? nil : journal.state.usageCursors,
                                                     guardGranted: binding.granted)
        } catch {
            // With no live daemon only read recent desktop activity. History
            // cannot establish that all queues are idle enough to switch.
            guard valid() else { return }
            if let issue = error as? CodexIssue, issue == .login,
               await failoverCredentialLoss(profile, pool: poolID, epoch: epoch) {
                return
            }
            if profile.current(at: Date())?.lowForGuard == true {
                rotationNotes[poolID] = "额度 ≤ 2%，主窗口实时连接不可用，请恢复守护。"
            }
            if (error as? CodexIssue) == .identity {
                rotationNotes[poolID] = "主窗口账号已变化，已暂停自动操作。"
            }
            let page = try? await accounts.recentThreads().0
            guard valid() else { return }
            var added = [Conversation]()
            do {
                try journal.update { state in
                    for row in page ?? [] where row.recent >= binding.granted && row.target.host == binding.host &&
                        row.target.account == binding.account && state.records[row.target.id] == nil {
                        guard (try? state.attach(row.target, to: poolID, at: Date())) != nil else { continue }
                        added.append(Conversation(target: row.target, title: row.title, status: .observing,
                                                  project: row.project, recent: row.recent))
                    }
                }
                conversations += added
            } catch { failure(error) }
            let targets = localTargets
            guard !targets.isEmpty else { return }
            let rows = try? await accounts.recentThreads(watching: targets, usage: journal.state.usageCursors).0
            if valid() { applyLocal(rows ?? [], targets: targets) }
            return
        }
        guard valid() else { return }
        do {
            try reconcile(threads, account: profile, instance: nil, main: binding)
            if profile.current(at: Date())?.lowForGuard == true,
               journal.state.rotationTargets(pool: poolID, observed: threads.map(\.observation)) == nil,
               let endpoint = Desktop.mainEndpoint() {
                // Missing rows can be old closed tabs. Only the complete live
                // inventory can distinguish them from a failed thread read.
                try await refreshUnloadedMain(binding, profile: profile, endpoint: endpoint)
                guard valid(), Desktop.mainEndpoint() == endpoint else { return }
            }
            _ = await rotateGuard(pool, source: profile, endpoint: nil, threads: threads)
        } catch { if valid() { failure(error) } }
    }
}

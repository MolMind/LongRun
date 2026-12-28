import AppKit
import LongRunCodex
import LongRunCore

extension PanelModel {
    func showMainWindow() async throws {
        try await Desktop.showMain()
    }

    func changeMainAccount(_ poolID: UUID) {
        guard let binding = mainGuard, binding.poolID == poolID, busy == nil, current == .home else { return }
        changingMain = binding
        selectedMainCodex = true
        selectedCodexID = nil
        pendingGuard = nil
        selectedPoolID = poolID
        push(.scope)
        refreshMainTurns()
    }

    func refreshMainTurns() {
        guard busy == nil, current == .scope, selectedMainCodex else { return }
        mainTurns = []
        selectedTurns = []
        mainTurnHint = nil
        perform("正在核对运行中的会话") { [self] in
            do {
                let rows = try await accounts.runningMainTurns()
                guard current == .scope, selectedMainCodex else { return }
                mainTurns = rows
                if rows.isEmpty { mainTurnHint = "当前没有运行中的会话。" }
            } catch let issue as CodexIssue {
                mainTurnHint = issue.message
            }
        }
    }

    func startMainGuard(_ candidates: [Profile], pool: UUID, epoch: UUID) async throws {
        guard let first = candidates.first else { throw PoolIssue.unavailableAccounts }
        let prior = changingMain
        var restarted = false
        var selected = mainTurns.filter { selectedTurns.contains($0.id) }
        if selected.isEmpty, !mainTurns.isEmpty { selected = mainTurns }
        if selected.isEmpty, Desktop.mainEndpoint() != nil {
            // The requested operation is atomic from the user's perspective.
            // Capture every active main-window turn before changing credentials.
            let live = try await accounts.runningMainTurns()
            if !live.isEmpty {
                mainTurns = live
                selected = live
            }
        }
        guard selected.count == mainTurns.count, prior == mainGuard else { throw CodexIssue.mainChanged }
        let knownThreads = selected.map(\.id) + journal.state.records.values
            .filter { $0.poolID == pool && $0.target.environment == .daily }.map { $0.target.thread }
        @MainActor func validate(_ choice: Profile, requireWindow: Bool = true) throws {
            try Task.checkCancellation()
            if requireWindow, try Desktop.mainApplication() == nil { throw CodexIssue.mainWindow }
            guard online, epoch == connectionEpoch, current == .scope, selectedPoolID == pool,
                  prior == mainGuard, selectedMainCodex, guardPools.contains(where: { $0.id == pool }),
                  guardMembers(in: pool).contains(where: {
                      $0.id == choice.id && $0.owner == choice.owner && $0.account == choice.account
                  }) else { throw PoolIssue.outdated }
        }
        if let old = prior?.accountID {
            try validate(first, requireWindow: false)
            try await Desktop.synchronizeTools(from: old, to: first.id)
            try validate(first, requireWindow: false)
        }
        var draft: MainDraft?
        if prior != nil, Desktop.mainEndpoint() == nil {
            draft = Desktop.captureDraft(endpoint: nil, threads: knownThreads)
            retainDraft(draft)
            // A stale guard can outlive the relay process. Recreate the managed
            // main window before interrupting or resuming its tracked turns.
            busy = "正在重新连接主窗口"
            try await Desktop.restartMain(accountID: first.id)
            restarted = true
        }
        if try Desktop.mainApplication() != nil { try validate(first) }
        if !selected.isEmpty {
            busy = "正在停止主窗口会话"
            try await accounts.interruptMain(selected) { try validate(first) }
        }
        busy = "正在准备并重开主窗口"
        if !restarted {
            draft = Desktop.captureDraft(endpoint: Desktop.mainEndpoint(), threads: knownThreads)
            retainDraft(draft)
            try await Desktop.restartMain(accountID: first.id)
        }
        let renderer = Desktop.mainEndpoint()
        try validate(first)
        if !selected.isEmpty {
            if prior != nil {
                busy = "正在重新打开主窗口会话"
                try await accounts.reopenMain(selected, to: first) { try validate(first) }
            } else {
                busy = "正在恢复主窗口会话"
                try await accounts.resumeMain(selected, to: first) { try validate(first) }
            }
        } else {
            // resumeMain performs the same account-membership check before it
            // restores a selected turn. Keep that check for the no-turn path,
            // where there is no resume call to establish the new identity.
            try await accounts.verifyMainAccount(first)
        }
        let choice = first
        let host = PrivateFiles.fingerprint("local", choice.owner)
        if prior != nil {
            let targets = journal.state.records.values.filter { $0.poolID == pool }.map(\.target)
            if targets.isEmpty {
                try journal.update { try $0.switchCodex(pool: pool, accountID: choice.id, account: choice.account, host: host) }
            } else {
                try applyHandoff(pool: pool, from: targets, to: choice, host: host)
            }
        } else {
            try journal.update {
                try $0.bindCodex(pool: pool, environmentID: book.pool(pool)?.environmentID, environment: .daily,
                                 host: host, account: choice.account, accountID: choice.id, at: grantTime)
            }
        }
        changingMain = nil
        mainTurns = []
        selectedTurns = []
        rotationNotes[pool] = nil
        rotationChecks[pool] = nil
        selectedMainCodex = false
        selectedPoolID = nil
        home()
        page = .tasks
        pendingWake = true
        if let main = try Desktop.mainApplication(), !main.isActive { _ = main.activate(options: []) }
        flash("已使用 " + choice.displayName + " 守护 Codex 主窗口")
        await returnToDraft(draft, destination: renderer)
    }
}

extension PanelModel {
    func observeMainGuard(_ binding: CodexGuard, profile: Profile, epoch: UUID) async {
        let poolID = binding.poolID
        guard let pool = book.pool(poolID) else { return }
        @MainActor func valid() -> Bool {
            online && epoch == connectionEpoch && !Task.isCancelled && busy == nil &&
            mainGuard == binding && book.pool(poolID) == pool
        }
        let threads: [LiveThread]
        do {
            threads = try await accounts.observeMain(profile, usage: journal.state.usageCursors)
        } catch {
            // With no live daemon only read recent desktop activity. History
            // cannot establish that all queues are idle enough to switch.
            guard valid() else { return }
            if profile.current(at: Date())?.lowForGuard == true {
                rotationNotes[poolID] = "额度 ≤ 2%，主窗口实时连接不可用，请恢复守护。"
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
            _ = await rotateGuard(pool, source: profile, endpoint: nil, threads: threads)
        } catch { if valid() { failure(error) } }
    }
}

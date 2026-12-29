import AppKit
import LongRunCodex
import LongRunCore

extension PanelModel {
    func setPhoneSwitch(_ enabled: Bool, for binding: CodexGuard) {
        guard !snapshot, busy == nil, !remoteOperations.contains(binding.poolID) else { return }
        do {
            try journal.update { try $0.allowPhoneSwitch(enabled, for: binding) }
            pendingWake = true
            didChange?()
            if enabled {
                flash("仅空闲时可从手机重开主窗口并切换默认登录。需有辅助功能权限以核对草稿。", for: 10)
            }
        } catch { failure(error) }
    }

    var phoneMain: PhoneCatalog.Main? {
        guard online, !demo, !snapshot, mainGuard?.permitsPhoneSwitch == true,
              let endpoint = Desktop.mainEndpoint(), let active = recognizedMain,
              active.pid == endpoint.desktop, let start = endpoint.launched,
              abs(active.start.timeIntervalSince(start)) < 0.001,
              let id = active.id, (0..<90).contains(Date().timeIntervalSince(active.checked)) else { return nil }
        return PhoneCatalog.Main(book: book, watch: journal.state, active: id, endpoint: endpoint.instance,
                                 unavailable: openAccountIDs.union(launchingAccountIDs).union(openingIsolatedIDs))
    }

    func switchFromPhone(_ account: Profile, command: PhoneRequest, service: MacPairingService) async throws {
        guard busy == nil, !accountsChanging, let main = phoneMain, main.candidates.contains(account.id),
              let source = book.members(main.binding.poolID).first(where: { $0.id == main.accountID }),
              let endpoint = Desktop.mainEndpoint(), endpoint.instance == main.endpoint,
              Desktop.running(account.id) == nil, remoteOperations.insert(main.binding.poolID).inserted
        else { throw PoolIssue.outdated }
        let pool = main.binding.poolID
        busy = "正在核对手机切换请求"
        defer { busy = nil; remoteOperations.remove(pool); pendingWake = true; didChange?() }
        let epoch = connectionEpoch
        func validate() throws {
            guard online, connectionEpoch == epoch, mainGuard == main.binding, !accountsChanging,
                  pairingService === service, service.authorized(command),
                  book.pool(pool)?.environmentID == main.binding.environmentID,
                  book.pool(pool)?.mode == .codex, !activeAPIs.contains(pool),
                  book.members(pool).contains(where: {
                      $0.id == account.id && $0.account == account.account && $0.owner == account.owner &&
                          $0.source == nil && !$0.needsLogin
                  }), Desktop.running(account.id) == nil else { throw PoolIssue.outdated }
        }
        while updating {
            try validate()
            try await Task.sleep(for: .milliseconds(50))
        }
        try validate()
        try await accounts.verifyMainAccount(source)
        try await readAccount(account, requireModel: true)
        guard let choice = book.members(pool).first(where: { $0.id == account.id }),
              choice.current(at: Date())?.lowForGuard == false else { throw CodexIssue.quota }
        let records = journal.state.records.values.filter { $0.poolID == pool }
        let targets = records.map(\.target)
        guard records.allSatisfy({ $0.failure == nil && [.completed, .ended, .resting, .cancelled].contains($0.status) }),
              Set(targets.map(\.thread)).count == targets.count else { throw CodexIssue.mainChanged }
        try validate()
        busy = "正在切换主窗口账号"
        try await accounts.switchMain(to: choice, controlled: true, expected: endpoint, expectedSource: source,
            beforeClose: { [self] in
            try validate()
            try await accounts.verifyMainAccount(source)
        }, confirmIdle: { [self] in
            try validate()
            guard journal.state.records.values.filter({ $0.poolID == pool }).count == records.count,
                  records.allSatisfy({ journal.state.records[$0.target.id] == $0 }),
                  Desktop.canRestartRemotely(endpoint, threads: targets.map(\.thread))
            else { throw CodexIssue.mainChanged }
        }, validate: validate)
        // Once the official server confirms the change the local journal must
        // follow it, even if the phone disconnects before the next sync.
        guard mainGuard == main.binding, let app = try Desktop.mainApplication(), let start = app.launchDate,
              let current = Desktop.mainEndpoint(), current.desktop == app.processIdentifier
        else { throw CodexIssue.mainChanged }
        try applyHandoff(pool: pool, from: targets, to: choice, host: PrivateFiles.fingerprint("local", choice.owner))
        recognizedMain = (app.processIdentifier, start, choice.id, Date())
        rotationNotes[pool] = nil
        rotationChecks[pool] = nil
        flash("已按手机请求切换主窗口至 " + choice.displayName)
    }
}

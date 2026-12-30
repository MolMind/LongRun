import Foundation
import LongRunCore
import LongRunCodex

extension PanelModel {
    static let webLoginTitle = "正在等待官方登录"

    private func nextAccountName(_ base: String) -> String {
        let names = Set(book.accounts.map(\.name))
        for number in 1...(names.count + 1) {
            let label = base + " \(number)"
            if !names.contains(label) { return label }
        }
        return base
    }

    private func finishAddition(_ profile: Profile, clearPending: Bool, existing: Bool = false, replacing: UUID? = nil) throws {
        try commit { book in
            if let email = profile.emailDigest,
               let i = book.accounts.firstIndex(where: { $0.source == .cockpit && $0.emailDigest == email && (replacing == nil || $0.id == replacing) }),
               replacing != nil || book.accounts.filter({ $0.emailDigest == email }).count == 1 {
                var verified = profile
                verified.cockpitSubscription = book.accounts[i].cockpitSubscription
                verified.name = book.accounts[i].name
                verified.poolID = book.accounts[i].poolID
                book.accounts[i] = verified
            } else if let i = book.accounts.firstIndex(where: { $0.id == profile.id }) {
                book.accounts[i] = profile
            } else {
                book.accounts.append(profile)
            }
            if clearPending { book.pending = nil; book.pendingKey = false }
        }
        didSaveAccount(profile, existing: existing, message: existing ? "已核实登录" : "已添加 " + profile.displayName)
    }

    private func didSaveAccount(_ profile: Profile, existing: Bool, message: String) {
        expiredLogins.remove(profile.id)
        backgroundLogin.remove(profile.id)
        try? commit { book in
            if let index = book.accounts.firstIndex(where: { $0.id == profile.id }) {
                book.accounts[index].guardLoginExpiredAt = nil
            }
        }
        quotaSchedule.clear(profile.id)
        modelUnavailableIDs.remove(profile.id)
        if case .importKey = current { back() }
        if case .webCredentials = current { back() }
        if current == .credentials || current == .loginChanged(profile.id) { back() }
        if !existing && routes.isEmpty {
            if page != .pools { page = .accounts }
            search = ""
            accountFilter = .all
            unassignedOnly = false
        }
        flash(message)
    }

    func linkCodex(_ previous: Profile? = nil) {
        guard current == .credentials || previous?.source == .linkedCodex else { return }
        perform("正在读取本机账号") { [self] in
            let name = previous?.name ?? nextAccountName("本机账号")
            var profile: Profile
            if demo {
                profile =
                    previous ?? book.accounts.first(where: { $0.source == .linkedCodex })
                    ?? DemoData.profile(name, remaining: 78, now: now)
                profile.source = .linkedCodex
                profile.needsLogin = false
                profile.readFailed = false
            } else {
                profile = try await accounts.linkedProfile(name: name, matching: previous)
            }
            try Task.checkCancellation()
            if previous == nil, book.accounts.contains(where: { $0.account == profile.account }) {
                if let i = book.accounts.firstIndex(where: { $0.account == profile.account && $0.owner == profile.owner && $0.source == .linkedCodex }) {
                    let old = book.accounts[i]
                    var restored = old
                    if let digest = profile.emailDigest {
                        restored.emailDigest = digest
                        restored.updateContact(profile.email)
                    }
                    if let sample = profile.history.last { restored.history.append(sample) }
                    restored.needsLogin = false
                    restored.readFailed = false
                    try finishAddition(restored, clearPending: false, existing: true)
                } else { flash("本机关联只读取额度，请选择「网页授权」更新已有账号的授权") }
                return
            }
            try finishAddition(profile, clearPending: false, existing: previous != nil)
        }
    }

    func authorizeWebLogin(_ login: WebLogin, selected: UUID? = nil) throws {
        guard current == .webCredentials(selected), busy == nil else { throw PoolIssue.outdated }
        guard book.pending == nil else { throw StorageError.busy }
        let target = try login.target(in: book.accounts, selected: selected)
        if let target, target.source != .cockpit {
            guard !isOpen(target), !refreshingQuotaIDs.contains(target.id),
                  try demo || accounts.readyForReauthorization(target) else { throw CodexIssue.instanceBusy }
        }
        signIn(existing: target, openOnExpiry: true, credentials: login)
    }

    func forgetWebLogin(_ profile: Profile) {
        guard current == .webCredentials(profile.id), busy == nil, profile.source == nil,
              book.accounts.contains(profile) else { return }
        do {
            if !demo { try WebLoginStore.delete(profile) }
        } catch { failure(error); return }
        expiredLogins.remove(profile.id)
        do {
            try commit { book in
                guard let index = book.accounts.firstIndex(of: profile) else { throw PoolIssue.outdated }
                book.accounts[index].openLoginOnExpiry = false
            }
            back()
            flash("已删除登录凭据并关闭自动打开授权页")
        } catch {
            back()
            flash("已删除登录凭据，但未能关闭自动打开授权页。", for: 10)
        }
    }

    private func storeAfterLogin(_ login: WebLogin?, id: UUID) {
        guard let login, !demo, let profile = book.accounts.first(where: { $0.id == id }) else { return }
        do {
            try WebLoginStore.save(login, for: profile)
            flash("已授权并保存登录凭据")
        } catch {
            flash("授权成功，但未能保存登录凭据。请在账号菜单中重新设置。", for: 10)
        }
    }

    func recoverExpiredLogin() {
        guard online, busy == nil, current == .home, operationMenu == nil, book.pending == nil,
              !syncingAccounts, !Task.isCancelled, !expiredLogins.isEmpty else { return }
        expiredLogins.formIntersection(book.accounts.filter {
            $0.source == nil && $0.needsLogin &&
                ($0.openLoginOnExpiry == true || backgroundLogin.contains($0.id))
        }.map(\.id))
        guard let account = book.accounts.first(where: {
            expiredLogins.contains($0.id) && !isOpen($0) && !refreshingQuotaIDs.contains($0.id)
                && (demo || (try? accounts.readyForReauthorization($0)) == true)
        }) else { return }
        // Consume once per expiry, including cancellation and timeout.
        expiredLogins.remove(account.id)
        signIn(existing: account)
    }

    func signIn(existing: Profile? = nil, copyOnly: Bool = false, launchAfterLogin: Bool = false,
                openOnExpiry: Bool? = nil, credentials: WebLogin? = nil) {
        if credentials != nil {
            guard case .webCredentials = current, book.pending == nil, !copyOnly else { return }
        } else {
            guard existing?.source != .apiKey, existing != nil || current == .credentials else { return }
        }
        // An expired session can still report a signed-in user. Authorize in
        // a fresh home so a wrong browser account never replaces that session.
        let renewing = existing.map {
            ($0.source == nil && $0.needsLogin) ||
                (credentials != nil && ($0.source == nil || $0.source == .linkedCodex))
        } ?? false
        if renewing || existing?.source == .cockpit {
            guard book.pending == nil else { flash("请先在「添加账号」中继续或取消未完成的登录"); return }
        }
        if existing == nil && book.pendingKey { flash("请先取消未完成的添加"); return }
        if let existing, busy == nil { expiredLogins.remove(existing.id) }
        perform(Self.webLoginTitle) { [self] in
            defer {
                webLogin.finish()
                if current == .webCredentials(nil), book.pending != nil { back() }
            }
            let importing = existing?.source == .cockpit
            let id = importing || renewing ? UUID() : existing?.id ?? book.pending ?? UUID()
            let name = existing?.name ?? nextAccountName("Codex")
            var profile: Profile
            if demo {
                if let credentials {
                    profile = existing.map { Profile(owner: $0.owner, account: $0.account, name: name) }
                        ?? DemoData.profile(name, remaining: 78, now: now)
                    profile.emailDigest = PrivateFiles.fingerprint(credentials.email.lowercased())
                    profile.updateContact(credentials.email)
                } else {
                    profile = existing ?? DemoData.profile(name, remaining: 78, now: now)
                }
                profile.needsLogin = false
                profile.readFailed = false
            } else {
                try await accounts.prepareLogin()
                var login = credentials
            if login == nil, renewing, let existing,
               (existing.openLoginOnExpiry == true || backgroundLogin.contains(existing.id)), !copyOnly {
                    login = try? WebLoginStore.read(existing)
                }
                try Task.checkCancellation()
                if existing == nil || importing || renewing { try commit { $0.pending = id } }
                let converting = existing?.source == .linkedCodex
                do {
                    profile = try await accounts.login(id: id, existing: converting || importing || renewing ? nil : existing, name: name) {
                        webLogin.present($0, copyOnly: copyOnly, accountName: existing?.displayName ?? credentials?.email, login: login)
                    }
                    try Task.checkCancellation()
                } catch {
                    if credentials != nil || renewing || ((existing == nil || importing) && shouldDiscardPending(after: error)) {
                        // Cancel the official pending login before forgetting its isolated home.
                        await cancelNewLogin(id, forceClear: error is StorageError || (error as? CodexIssue) == .keychain)
                    }
                    throw error
                }
                if let login, !login.matches(profile) {
                    await cancelNewLogin(id)
                    throw CodexIssue.identity
                }
                if importing, let existing {
                    guard let email = existing.emailDigest, email == profile.emailDigest,
                          !book.accounts.contains(where: { $0.account == profile.account }) else {
                        try await accounts.remove(id: id, account: profile)
                        try commit { $0.pending = nil }
                        throw CodexIssue.identity
                    }
                }
                if converting, !renewing, let existing {
                    guard profile.owner == existing.owner && profile.account == existing.account else {
                        try await accounts.remove(id: id, account: profile)
                        throw CodexIssue.identity
                    }
                    profile.cockpitSubscription = existing.cockpitSubscription
                    profile.poolID = existing.poolID
                    var history = existing.history
                    if let reading = profile.history.last { history.append(reading) }
                    profile.history = history
                }
            }
            profile.source = nil
            if openOnExpiry == true { profile.openLoginOnExpiry = true }
            if renewing, let existing, !demo || credentials != nil {
                do {
                    // renewingLogin checks both ownership and workspace before
                    // transferring the new login to the original account ID.
                    try replaceAuthorization(existing, with: profile)
                } catch {
                    await cancelNewLogin(id)
                    throw error
                }
                storeAfterLogin(credentials, id: existing.id)
                if launchAfterLogin, !demo, let saved = book.accounts.first(where: { $0.id == existing.id }) {
                    webLogin.finish()
                    busy = "正在打开 Codex"
                    try await showAccount(saved)
                }
                return
            }
            if existing == nil, let duplicate = book.accounts.first(where: { $0.account == profile.account }) {
                guard duplicate.owner == profile.owner, credentials == nil || duplicate.emailDigest == nil else {
                    await cancelNewLogin(id)
                    throw CodexIssue.identity
                }
                try replaceAuthorization(duplicate, with: profile)
                storeAfterLogin(credentials, id: duplicate.id)
                return
            }
            try finishAddition(profile, clearPending: existing == nil || importing,
                               existing: existing != nil, replacing: importing ? existing?.id : nil)
            storeAfterLogin(credentials, id: profile.id)
            if launchAfterLogin && !demo {
                webLogin.finish()
                busy = "正在打开 Codex"
                try await showAccount(profile)
            }
        }
    }

    private func replaceAuthorization(_ previous: Profile, with fresh: Profile) throws {
        func save(_ updated: Profile) throws {
            try commit { book in
                guard let index = book.accounts.firstIndex(of: previous),
                      demo || book.pending == fresh.id else { throw CodexIssue.credentialChanged }
                book.accounts[index] = updated
                book.pending = nil
                book.pendingKey = false
            }
        }
        if demo {
            try save(previous.renewingLogin(from: fresh))
        } else {
            try accounts.renewLogin(previous, from: fresh, save: save)
        }
        didSaveAccount(previous, existing: true, message: "已更新「" + previous.displayName + "」的授权")
    }

    func addKey(_ input: String, json: Bool) {
        guard current == .importKey(json: json) else { return }
        guard book.pending == nil else { flash("请先在「添加账号」中继续或取消未完成的登录"); return }
        let name = nextAccountName("API Key")
        do {
            if demo {
                var profile = Profile(owner: UUID().uuidString, account: UUID().uuidString, name: name)
                profile.source = .apiKey
                try finishAddition(profile, clearPending: false)
                return
            }
            let key = try PlatformKey(input, allowJSON: json)
            perform("正在保存到钥匙串") { [self] in
                try await accounts.prepareLogin()
                let id = UUID()
                try commit {
                    $0.pending = id; $0.pendingKey = true
                }
                do {
                    let profile = try await accounts.addAPIKey(key, id: id, name: name)
                    if let previous = book.accounts.first(where: { $0.account == key.fingerprint }) {
                        try replaceAuthorization(previous, with: profile)
                    } else {
                        try finishAddition(profile, clearPending: true)
                    }
                } catch {
                    await cancelNewLogin(id)
                    throw error
                }
            }
        } catch { failure(error) }
    }

    func cancelWebLogin() {
        guard busy == Self.webLoginTitle else { return }
        operation?.cancel()
        webLogin.finish()
    }

    private func shouldDiscardPending(after error: Error) -> Bool {
        if error is CancellationError { return true }
        if (error as? CodexIssue) == .keychain { return true }
        if let storage = error as? StorageError {
            if case .busy = storage { return false }
            return true
        }
        return false
    }

    private func clearPending(_ id: UUID) {
        guard book.pending == id else { return }
        do {
            try commit {
                $0.pending = nil
                $0.pendingKey = false
            }
        } catch {
            // Keep the pending marker if the archive itself cannot be written.
            // The next launch can still offer the recovery action.
        }
    }

    private func cancelNewLogin(_ id: UUID, forceClear: Bool = false) async {
        guard !demo, book.pending == id else { return }
        let pendingKey = book.pendingKey
        // Cancellation of the foreground operation must not cancel cleanup.
        do {
            try await Task { try await accounts.remove(id: id, account: nil, pendingKey: pendingKey) }.value
            clearPending(id)
        } catch {
            if forceClear { clearPending(id) }
            // Keep the pending record actionable after an uncertain logout.
        }
    }

    func discardPending() {
        guard let pending = book.pending, !demo else { return }
        perform("正在取消未完成的添加") { [self] in
            do {
                try await accounts.remove(id: pending, account: nil, pendingKey: book.pendingKey)
            } catch {
                guard shouldDiscardPending(after: error) else { throw error }
            }
            clearPending(pending)
        }
    }
}

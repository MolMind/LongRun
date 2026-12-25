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
        quotaSchedule.clear(profile.id)
        modelUnavailableIDs.remove(profile.id)
        if case .importKey = current { back() }
        if current == .credentials || current == .loginChanged(profile.id) { back() }
        if !existing && routes.isEmpty {
            if page != .pools { page = .accounts }
            search = ""
            accountFilter = .all
            unassignedOnly = false
        }
        flash(existing ? "已核实登录" : "已添加 " + profile.displayName)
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
                } else { flash("这个账号已添加") }
                return
            }
            try finishAddition(profile, clearPending: false, existing: previous != nil)
        }
    }

    func signIn(existing: Profile? = nil, copyOnly: Bool = false, launchAfterLogin: Bool = false) {
        guard existing?.source != .apiKey, existing != nil || current == .credentials else { return }
        if let existing, existing.source == .cockpit {
            guard book.pending == nil else { flash("请先在「添加账号」中继续或取消未完成的登录"); return }
        }
        if existing == nil && book.pendingKey { flash("请先取消未完成的添加"); return }
        perform(Self.webLoginTitle) { [self] in
            defer { webLogin.finish() }
            let importing = existing?.source == .cockpit
            let id = importing ? UUID() : existing?.id ?? book.pending ?? UUID()
            let name = existing?.name ?? nextAccountName("Codex")
            var profile: Profile
            if demo {
                profile = existing ?? DemoData.profile(name, remaining: 78, now: now)
                profile.needsLogin = false
                profile.readFailed = false
            } else {
                try await accounts.prepareLogin()
                if existing == nil || importing { try commit { $0.pending = id } }
                let converting = existing?.source == .linkedCodex
                do {
                    profile = try await accounts.login(id: id, existing: converting || importing ? nil : existing, name: name) {
                        webLogin.present($0, copyOnly: copyOnly)
                    }
                    try Task.checkCancellation()
                } catch {
                    if existing == nil || importing, shouldDiscardPending(after: error) {
                        // Cancel the official pending login before forgetting its isolated home.
                        await cancelNewLogin(id, forceClear: error is StorageError || (error as? CodexIssue) == .keychain)
                    }
                    throw error
                }
                if importing, let existing {
                    guard let email = existing.emailDigest, email == profile.emailDigest,
                          !book.accounts.contains(where: { $0.account == profile.account }) else {
                        try await accounts.remove(id: id, account: profile)
                        try commit { $0.pending = nil }
                        throw CodexIssue.identity
                    }
                }
                if converting, let existing {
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
            if existing == nil, let duplicate = book.accounts.first(where: { $0.account == profile.account }) {
                if !demo { try await accounts.remove(id: id, account: profile) }
                try commit { $0.pending = nil }
                flash("「" + duplicate.displayName + "」已在账号列表中")
                return
            }
            try finishAddition(profile, clearPending: existing == nil || importing,
                               existing: existing != nil, replacing: importing ? existing?.id : nil)
            if launchAfterLogin && !demo {
                webLogin.finish()
                busy = "正在打开 Codex"
                try await showAccount(profile)
            }
        }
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
            if book.accounts.contains(where: { $0.account == key.fingerprint }) {
                flash("此 API Key 已添加")
                return
            }
            perform("正在保存到钥匙串") { [self] in
                try await accounts.prepareLogin()
                let id = UUID()
                try commit {
                    $0.pending = id; $0.pendingKey = true
                }
                do {
                    let profile = try await accounts.addAPIKey(key, id: id, name: name)
                    try finishAddition(profile, clearPending: true)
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

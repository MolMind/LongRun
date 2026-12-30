import AppKit
import Foundation
import SwiftUI
import LongRunCore
import LongRunCodex

@MainActor enum PanelReview {
    struct Failure: Error {
        let stage: String
        init(_ stage: String) { self.stage = stage }
    }
    /// Drive the same read-only adapter used after a live desktop read. Never
    /// start a real client or send a system notification in this check.
    static func checkReconciliation() throws {
        let model = try PanelModel(demo: true)
        let instance = UUID()
        let now = Date()
        let origin = try model.book.create(name: "窗口任务").id
        let a = DemoData.profile("A", remaining: 0, now: now, resetHour: 28, pool: origin)
        var b = DemoData.profile("B", remaining: 0, now: now, resetHour: 28, pool: origin)
        b.readFailed = true
        model.book.accounts = [a, b]
        model.window = a.id
        model.windowPoolID = origin
        var notices = [Notice]()
        model.notify = { notice, _ in notices.append(notice) }
        let target = Target(
            environment: .isolated(a.id), host: instance.uuidString, account: a.account,
            workspace: "fixture", thread: "primary")
        let other = Target(
            environment: .isolated(a.id), host: instance.uuidString, account: a.account,
            workspace: "fixture", thread: "secondary")
        func item(_ target: Target, _ activity: Activity) -> LiveThread {
            let event = Observation(
                target: target, turn: "failed", activity: activity, time: Date(),
                input: .unavailable, completedAt: now - 120)
            return LiveThread(title: "同名对话", observation: event, created: now - 300, directory: "/test/LongRun/")
        }
        let list = [item(target, .exhausted(willRetry: false, terminal: true)), item(other, .approval)]
        do {
            try model.reconcile(list, account: a, instance: UUID())
            throw Failure("stale window accepted")
        } catch CodexIssue.ownership {}
        guard model.journal.state.records.isEmpty else { throw Failure("stale window journal") }
        try model.reconcile(list, account: a, instance: instance)
        guard model.conversations.isEmpty, model.guardCandidates.count == 2, model.projectGroups.first?.name == "LongRun" else { throw Failure("implicit grant") }
        var usage = item(other, .running)
        usage.usage = ThreadUsage(42, source: .index)
        try model.reconcile([usage], account: a, instance: instance, launched: now - 600)
        guard model.journal.state.records.isEmpty,
              model.journal.state.review.last?.usage?.tokens == 42,
              model.journal.state.review.last?.usage?.seconds == 0
        else { throw Failure("owned window usage requires a guard or became guard time") }
        try model.reconcile(list, account: a, instance: instance)
        let recent = Target(environment: .daily, host: "local", account: "reader", workspace: "other", thread: "new")
        let older = Target(environment: .daily, host: "local", account: "reader", workspace: "other", thread: "old")
        model.localCandidates = [
            Conversation(target: older, title: "old", status: .observing, project: "Z", recent: now - 800),
            Conversation(target: recent, title: "new", status: .observing, project: "Z", recent: now)
        ]
        guard model.projectGroups.count == 2, model.projectGroups.first?.tasks.map(\.title) == ["new", "old"],
              model.journal.state.records.isEmpty else { throw Failure("recent project order") }
        model.localCandidates = []
        let choice = model.guardCandidates[0]
        try model.bindGuard(choice, pool: origin)
        let second = model.guardCandidates[0]
        try model.bindGuard(second, pool: origin)
        guard model.conversations.count == 2, model.journal.state.records.count == 2 else {
            throw Failure("two guards")
        }
        model.revoke(second)
        model.toggleAPI(origin)
        guard model.current == .home, model.activeAPIs.isEmpty else { throw Failure("guard to API") }
        try model.reconcile(list, account: a, instance: instance)
        guard notices.isEmpty, model.conversations.count == 1 else { throw Failure("unknown quota") }
        model.book.accounts[1].readFailed = false
        try model.reconcile(list, account: a, instance: instance)
        try model.reconcile(list, account: a, instance: instance)
        guard notices == [.exhausted] else { throw Failure("exhaustion dedup") }
        model.book.accounts[0].history.append(
            Reading(
                account: a.account, checked: Date(),
                windows: [
                    .init(id: "daily", minutes: 300, remaining: 96, reset: now + 3600)
                ], allowed: true))
        let refreshed = model.book.accounts[0]
        try model.reconcile(list, account: refreshed, instance: instance)
        try model.reconcile(list, account: refreshed, instance: instance)
        guard notices == [.exhausted, .manual],
            model.journal.state.records[target.id]?.status == .missingProof,
            model.journal.state.records[target.id]?.failure?.intent == nil,
            model.journal.state.records[other.id] == nil
        else { throw Failure("unsafe recovery") }
        guard let task = model.conversations.first(where: { $0.id == target.id }) else { throw Failure("wrong target") }
        try model.reconcile([item(target, .ended)], account: refreshed, instance: instance)
        try model.reconcile([], account: refreshed, instance: instance)
        let dots = SessionStatusDots(model: model, sessions: model.conversations)
        guard dots.visible(at: now + 59).first?.status == .ended, dots.visible(at: now + 60).isEmpty,
              model.conversations.count == 1, model.journal.state.records[target.id] != nil
        else { throw Failure("completed tab dot expiration") }
        try model.reconcile([item(target, .running)], account: refreshed, instance: instance)
        try model.reconcile([], account: refreshed, instance: instance)
        guard SessionStatusDots(model: model, sessions: model.conversations).visible(at: now + 600).first?.status == .disconnected
        else { throw Failure("lost active tab must stay visible") }
        model.revoke(task)
        try model.reconcile(list, account: refreshed, instance: instance)
        guard model.conversations.isEmpty && model.journal.state.records[target.id] == nil else {
            throw Failure("revoked conversation was re-added")
        }
        print("PASS isolated observation: host ownership, identical names, quota, approval, dedup, revoke, zero sends")
    }

    // Use a dedicated temporary v1 fixture. The original profile must be byte-identical.
    static func checkMigration() throws {
        let root = PrivateFiles.root
        let previous = root.appending(path: "profiles.json")
        let destination = root.appending(path: "workspace.json")
        guard !FileManager.default.fileExists(atPath: destination.path),
            let prior = try PrivateFiles.read(Book.self, from: previous),
            let original = prior.accounts.first, prior.accounts.count == 1, original.needsLogin,
            prior.members(prior.pools.first?.id).count == 1
        else { throw Failure("migration preconditions") }
        let bytes = try Data(contentsOf: previous)
        let model = try PanelModel()
        guard let task = model.book.pools.first, model.book.pools.count == 2,
            model.book.pools.map(\.name) == prior.pools.map(\.name),
            model.book.members(task.id).first?.id == original.id,
            model.book.accounts[0].history == original.history,
            model.book == (try PrivateFiles.read(Book.self, from: destination)),
            model.activeAPIs.isEmpty, model.window == nil
        else { throw Failure("migration") }
        let next = try model.commit { try $0.create(name: "测试任务") }
        guard model.move(original.id, to: next.id),
            try Data(contentsOf: previous) == bytes,
            model.book == (try PrivateFiles.read(Book.self, from: destination))
        else { throw Failure("migration save") }
        print("PASS v1 profile upgrade to multi-pool workspace, original unchanged, move persisted")
    }

    // Two separate invocations in the same temporary application support folder.
    // Only the in-memory demo host can receive an action during this check.
    static func checkRestart(prepare: Bool) async throws {
        let model = try PanelModel()
        let loop = GuardLoop(journal: model.journal)
        guard model.window == nil, model.activeAPIs.isEmpty else { throw Failure("unexpected startup effect") }
        if prepare {
            guard model.book.accounts.isEmpty, model.conversations.isEmpty else { throw Failure("nonempty home") }
            var profile = DemoData.profile("测试档案", remaining: 0, now: Date())
            profile.needsLogin = true
            try model.commit { book in
                let initial = try book.create(name: "已保留")
                let target = try book.create(name: "测试任务")
                _ = try book.create(name: "本机演示")
                book.accounts = [profile]
                try book.move(profile.id, to: initial.id)
                try book.move(profile.id, to: target.id)
            }
            let item = DemoData.task("private-fixture-title", profile: profile, daily: false, status: .waiting(nil))
            try model.journal.update { try $0.bind(item.target, to: model.book.pools[1].id, at: Date() - 8000) }
            let host = DemoHost(item, at: Date())
            host.dropConnectionAfterStart = true
            do {
                try await loop.check(item.target, with: host)
                throw Failure("missing interruption")
            } catch let error as URLError where error.code == .networkConnectionLost {}
            guard host.receipt != nil, model.journal.state.records[item.id]?.status == .uncertain else {
                throw Failure("missing intent")
            }
        } else {
            guard model.book.accounts.count == 1, model.book.pools.count == 3,
                model.book.members(model.book.pools[1].id).count == 1, model.book.pools[1].name == "测试任务",
                let entry = model.conversations.first, model.conversations.count == 1,
                model.guardedPool(model.book.pools[1].id), entry.title != "private-fixture-title", entry.status == .uncertain,
                let intent = model.journal.state.records[entry.id]?.failure?.intent
            else { throw Failure("restore") }
            let host = DemoHost(entry, at: Date())
            try await loop.check(entry.target, with: host)
            guard host.receipt == nil else { throw Failure("duplicate after restart") }
            host.receipt = intent
            try await loop.check(entry.target, with: host)
            let review = model.journal.state.review
            guard review.reduce(0, { $0 + $1.intents }) == 1,
                review.reduce(0, { $0 + $1.confirmed }) == 1
            else { throw Failure("missing receipt") }
            model.revoke(entry)
            guard model.journal.state.records.isEmpty else { throw Failure("cancel") }
            print("PASS cross-process restart: one durable intent, zero resends, one correlated receipt")
        }
    }

    static func checkPairingExpiry() async throws {
        let model = try PanelModel(demo: true)
        func fixture(_ id: String, expires: Date) throws -> PairInvitation {
            let fields: [String: Any] = [
                "inviteId": id, "tenantId": "test", "deviceId": "test", "displayName": "Mac",
                "pairingVersion": 1, "devicePublicKey": "test", "agreementPublicKey": "test",
                "relay": "wss://example.invalid", "scopes": ["session.read"],
                "expiresAt": expires.timeIntervalSinceReferenceDate,
            ]
            return try JSONDecoder().decode(PairInvitation.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let old = try fixture("old", expires: .distantPast)
        let current = try fixture("current", expires: Date() + 0.12)
        model.push(.pairing)
        model.pairingInvitation = current
        await model.refreshWhenExpired(old)
        guard model.pairingInvitation == current else { throw Failure("stale QR timer") }
        // Demo stops at the network boundary, after clearing the expired invitation.
        await model.refreshWhenExpired(current)
        guard Date() >= current.expiresAt, model.pairingInvitation == nil, model.pairingError != nil
        else { throw Failure("QR expiry did not request a replacement") }
        model.pairingInvitation = old
        model.home()
        await model.refreshWhenExpired(old)
        guard model.pairingError == nil, model.pairingInvitation == nil else { throw Failure("closed QR dialog") }
        print("PASS QR expiry, stale invitation and dismissal")
    }

    static func verify() async throws {
        try await checkSettings()
        try checkStatistics()
        try await checkPairingExpiry()
        try checkReconciliation()
        try await checkGuardAccounts()
        try await checkClient()
        try await checkServices()
        try await checkNativeClient()
        let model = try PanelModel(demo: true)
        model.load(.empty)
        guard model.book.accounts.isEmpty, model.activeAPIs.isEmpty, model.conversations.isEmpty else {
            throw Failure("empty")
        }
        model.addAccount()
        model.linkCodex()
        await model.operation?.value
        model.addAccount()
        model.linkCodex()
        await model.operation?.value
        guard let linked = model.book.accounts.first, linked.source == .linkedCodex, model.book.accounts.count == 1 else {
            throw Failure("duplicate local account")
        }
        model.home()
        model.load(.empty)
        model.addAccount()
        model.signIn()
        await model.operation?.value
        guard model.book.accounts.count == 1, model.window == nil, model.activeAPIs.isEmpty else {
            throw Failure("account")
        }
        model.addAccount()
        guard model.current == .credentials else { throw Failure("second account should open methods directly") }
        model.signIn()
        await model.operation?.value
        guard model.book.accounts.count == 2 else { throw Failure("second") }
        model.load(.choose)
        let selected = model.guardCandidates[0]
        model.selectGuard(selected)
        model.launch()
        guard model.conversations.count == 1, model.window == nil, model.journal.state.records.count == 1 else {
            throw Failure("grant")
        }
        model.demoResume(selected)
        await model.operation?.value
        guard model.conversations[0].resumed != nil, model.indicator == .running(attention: false) else {
            throw Failure("resume")
        }
        model.requestStop(selected)
        guard model.current == .stopGuard(selected.id), model.conversations.count == 1 else { throw Failure("stop prompt") }
        model.back()
        model.confirmStop(selected.id)
        guard model.conversations.count == 1, model.journal.state.records.count == 1 else { throw Failure("cancel stop") }
        model.requestStop(selected)
        model.confirmStop(selected.id)
        guard model.current == .home else { throw Failure("stop did not dismiss") }
        guard model.journal.state.records.isEmpty, model.conversations.isEmpty else { throw Failure("revoke") }
        model.load(.groupScope)
        model.launch()
        await model.operation?.value
        guard model.window == model.book.accounts.first?.id && model.windowPoolID == model.book.pools.first?.id else {
            throw Failure("scope")
        }
        model.load(.empty)
        model.newPool()
        model.candidateName = "测试"
        model.savePool(nil)
        guard let id = model.spotlight else { throw Failure("api creation") }
        let api = try model.service(id)
        model.book.accounts.append(DemoData.profile("API 账号", remaining: 80, now: model.now, pool: id))
        model.toggleAPI(id)
        guard model.current == .startAPI(id), api.address == nil else { throw Failure("API confirmation required") }
        model.confirmStartAPI(id)
        await model.operation?.value
        guard api.address != nil && model.book.accounts.count == 1 && model.window == nil,
            model.activeAPIs.contains(id) else {
            throw Failure("api")
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let presenter = LoginPresenter()
        let demoLink = URL(string: "https://auth.openai.com/longrun-fixture")!
        guard presenter.present(demoLink, copyOnly: true, board: board),
            presenter.ready, presenter.copied, board.string(forType: .string) == demoLink.absoluteString,
            board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true else {
            throw Failure("copy-only browser link")
        }
        presenter.finish()
        guard !presenter.ready, board.string(forType: .string) == nil else { throw Failure("stale authorization link") }
        _ = presenter.present(demoLink, copyOnly: true, board: board)
        board.clearContents()
        board.setString("later value", forType: .string)
        presenter.finish()
        guard board.string(forType: .string) == "later value" else { throw Failure("later clipboard content") }
        print("PASS transient authorization link, clearing and preserving newer clipboard entries")
        model.copy(false, in: id, to: board)
        guard board.string(forType: .string) == api.address else { throw Failure("API address") }
        model.copy(true, in: id, to: board)
        let first = api.secret
        guard board.string(forType: .string) == first,
            board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true
        else { throw Failure("API copy") }
        model.rotateKey(id)
        guard api.secret != first && board.string(forType: .string) == nil else { throw Failure("key rotation") }
        model.copy(true, in: id, to: board)
        board.clearContents()
        board.setString("fixture", forType: .string)
        api.stop()
        guard board.string(forType: .string) == "fixture" else { throw Failure("changed clipboard") }
        print("PASS private pasteboard: address, concealed key, rotation, preserve later copy")
        print("PASS panel model: individual grant, resume, stop confirmation, direct account methods, scope, API-only")
    }
}

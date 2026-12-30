import AppKit
import LongRunCore
import LongRunCodex
import SwiftUI

extension PanelReview {
    static func checkGuardAccounts() async throws {
        let model = try PanelModel(demo: true)
        model.load(.groupScope)
        let pool = model.book.pools[0]
        let time = model.now
        var linked = model.book.accounts[0]
        linked.source = .linkedCodex
        var login = DemoData.profile("需要登录", remaining: 95, now: time, pool: pool.id)
        login.needsLogin = true
        let empty = DemoData.profile("额度用尽", remaining: 0, now: time, pool: pool.id)
        let stale = DemoData.profile("上次读数", remaining: 90, now: time - 400, pool: pool.id)
        let eligible = model.book.accounts[1]
        let other = model.book.accounts[2]
        model.book.accounts = [linked, login, empty, stale, eligible, other]
        model.window = empty.id
        model.windowPoolID = pool.id
        guard try model.launchPool(for: eligible, managed: false) == nil,
              try model.launchPool(for: empty, managed: false) == nil,
              try model.launchPool(for: empty, managed: true)?.environmentID == pool.environmentID
        else { throw Failure("account launch must keep its own home while guard uses the pool") }
        let ids = Set(model.book.accounts.map(\.id))
        guard model.operations(for: .account(linked.id)) == [.webLogin, .removeAccount],
            model.operations(for: .account(login.id)) == [.signIn, .autoLogin, .webCredentials, .removeAccount],
            model.operations(for: .account(eligible.id)) == [.switchMain, .autoLogin, .webCredentials, .removeAccount],
            model.accountStatus(empty) == "额度用尽", model.accountStatus(linked) == "本机只读",
            model.orderedMembers(pool.id).first?.id == eligible.id,
            model.guardOrder(in: pool.id, verified: ids, preferred: empty.id, at: time) == [eligible]
        else { throw Failure("account actions or preferred ineligible window") }
        model.search = "STUDIO.2"
        guard model.visibleAccounts == [eligible], eligible.displayName == "studio.2@example.com"
        else { throw Failure("email search including legacy nickname") }
        model.search = ""
        let epoch = model.connectionEpoch
        try model.recordReadFailure(CodexIssue.timeout, for: eligible, epoch: epoch, at: time + 1)
        let failed = model.book.accounts[4]
        model.refreshingQuotaIDs = [linked.id, failed.id]
        let cached = model.accountQuota(failed)
        guard model.accountStatus(failed).contains("上次读数"), cached.allSatisfy({ $0.summary.cached }),
            cached.map(\.summary.remaining) == [70, 16], !failed.needsLogin,
            model.tickInterval(active: false, at: time + 1) <= 8,
            model.guardOrder(in: pool.id, verified: ids, preferred: failed.id, at: time + 1).isEmpty
        else { throw Failure("retry must not grant cached quota") }
        model.refreshingQuotaIDs = []
        model.launch()
        await model.operation?.value
        guard model.current == .scope, model.journal.state.guards.isEmpty,
            model.message == PoolIssue.unavailableAccounts.message, model.window == empty.id,
            model.book.pending == nil else { throw Failure("unexpected sign-in or window for unavailable pool") }
        let reading = Reading(account: failed.account, checked: time + 3, windows: [
            .init(id: "s", minutes: 300, remaining: 68, reset: time + 7200)
        ], allowed: true)
        do {
            try model.recordReading(reading, email: nil, for: failed, epoch: UUID(), at: time + 3)
            throw Failure("late result from old connection")
        } catch CodexIssue.disconnected {}
        try model.recordReading(reading, email: "verified@example.com", for: failed, epoch: epoch, at: time + 3)
        let recovered = model.book.accounts[4]
        let refreshed = model.accountQuota(recovered)
        guard recovered.displayName == "verified@example.com", recovered.current(at: model.now) == reading,
            refreshed.map(\.summary.remaining) == [68], refreshed.first?.summary.cached == false,
            model.quotaSchedule.nextCheck(for: recovered, at: model.now) == time + 243
        else { throw Failure("successful read was hidden or retry not cleared") }
        model.launch()
        await model.operation?.value
        guard model.current == .home, model.window == recovered.id, model.book.pending == nil,
            model.journal.state.guards[pool.id]?.accountID == recovered.id,
            let original = model.conversations.first else { throw Failure("fallback to newly verified account") }
        let unrelated = Conversation(
            target: Target(environment: .isolated(other.id), host: "another", account: other.account,
                           workspace: original.target.workspace, thread: original.target.thread),
            title: original.title, status: .running)
        model.conversations.append(unrelated)
        let replacement = DemoData.profile("备用", remaining: 90, now: time, pool: pool.id)
        model.book.accounts.append(replacement)
        let small = DemoData.profile("低额度", remaining: 1, now: time, pool: pool.id)
        let outside = DemoData.profile("其他池", remaining: 100, now: time, pool: UUID())
        model.book.accounts += [small, outside]
        model.busy = "正在恢复守护 Codex"
        guard try await model.verifiedGuardCandidates(in: pool.id, replacing: recovered.id, manualRecovery: true).first?.id == replacement.id
        else { throw Failure("manual recovery failed to select same-pool replacement") }
        model.busy = nil
        guard try await model.verifiedGuardCandidates(in: pool.id, replacing: recovered.id).first?.id == replacement.id
        else { throw Failure("rotation must prefer a healthy same-pool account") }
        guard let binding = model.journal.state.guards[pool.id] else { throw Failure("missing source guard") }
        let preparation = PreparedSpare(binding: binding, epoch: epoch, member: replacement, main: nil)
        let members = model.guardMembers(in: pool.id)
        guard preparation.candidate(for: binding, epoch: epoch, members: members, at: time + 5)?.id == replacement.id,
              preparation.candidate(for: binding, epoch: UUID(), members: members, at: time + 5) == nil,
              preparation.candidate(for: binding, epoch: epoch, members: members, at: time + 121) == nil
        else { throw Failure("guard preparation is stale or crossed connections") }
        model.book.accounts.removeLast(2)
        do {
            _ = try model.launchPool(for: replacement, managed: false)
            throw Failure("manual launch on a guarded pool")
        } catch PoolIssue.apiGuardConflict {}
        let event = Observation(target: original.target, turn: "test-handoff", activity: .running, time: time)
        try model.applyHandoff(pool: pool.id, from: [original.target], to: replacement, host: "new", claiming: [event])
        guard let nextBinding = model.journal.state.guards[pool.id], let newTarget = model.conversations.first?.target
        else { throw Failure("handoff did not persist a new binding") }
        do {
            let replay = Observation(target: newTarget, turn: event.turn, activity: .running, time: time)
            _ = try model.journal.state.checkRotationClaims([replay], binding: nextBinding)
            throw Failure("handoff allowed duplicate continuation")
        } catch PoolIssue.outdated {}
        print("PASS account homes, guarded pools and one-shot handoff")
        guard model.conversations.last == unrelated, model.conversations[0].target.account == replacement.account,
            model.journal.state.records[original.id] == nil else { throw Failure("handoff leaked across pools") }
        try model.recordReadFailure(CodexIssue.identity, for: recovered, epoch: epoch, at: time + 4)
        guard model.accountStatus(model.book.accounts[4]) == "需要登录",
            model.accountQuota(model.book.accounts[4]).isEmpty else { throw Failure("identity failure shown as cache") }
        model.rotationChecks[pool.id] = .distantFuture
        model.rotationNotes[pool.id] = "uncertain"
        model.preparedSpares[pool.id] = preparation
        model.revokeCodex(pool.id)
        guard model.rotationChecks[pool.id] == nil, model.rotationNotes[pool.id] == nil,
              model.preparedSpares[pool.id] == nil else { throw Failure("guard revocation retained rotation state") }
        model.beginGuard()
        model.selectMainCodex()
        guard model.current == .scope, model.selectedMainCodex, model.selectedCodexID == nil,
              model.guardPools.contains(where: { $0.id == pool.id }) else { throw Failure("main selection") }
        try model.journal.update {
            try $0.bindCodex(pool: pool.id, environmentID: pool.environmentID, environment: .daily,
                             host: "main", account: replacement.account, accountID: replacement.id, at: time)
        }
        guard model.guardPools.isEmpty, model.guardedCodexAccounts.isEmpty,
              let main = model.mainGuard else { throw Failure("duplicate main guard") }
        let local = Target(environment: .daily, host: main.host, account: replacement.account,
                           workspace: "local", thread: "existing")
        try model.reconcile([LiveThread(title: "本机会话", observation: Observation(
            target: local, turn: "one", activity: .running, time: time), created: time - 500)],
            account: replacement, instance: nil, main: main)
        guard model.journal.state.records[local.id]?.poolID == pool.id else { throw Failure("main discovery") }
        model.rotatingPool = pool.id
        model.recoverGuard(pool.id)
        guard model.busy == nil, model.operation == nil, model.mainGuard == main, model.rotatingPool == pool.id
        else { throw Failure("manual recovery interrupted an automatic account switch") }
        model.rotatingPool = nil
        model.revokeCodex(pool.id)
        guard model.mainGuard == nil, model.journal.state.records[local.id] == nil else { throw Failure("main revocation") }
        model.home()
        guard !model.chooseMainTurns([], for: replacement, binding: nil), model.current == .home else {
            throw Failure("idle main switch opened a confirmation page")
        }
        do {
            _ = try model.mainApplicationForLaunch()
            throw Failure("demo invoked the live desktop")
        } catch CodexIssue.ownership {}
        let monitor = try PanelModel(demo: true)
        monitor.load(.groupScope)
        let linkedPool = monitor.book.pools[0]
        linked.poolID = linkedPool.id
        monitor.book.accounts = [linked]
        monitor.selectMainCodex()
        guard monitor.guardPools.contains(where: { $0.id == linkedPool.id }), monitor.guardMembers(in: linkedPool.id).isEmpty
        else { throw Failure("read-only main account eligibility") }
        try monitor.journal.update {
            try $0.bindCodex(pool: linkedPool.id, environmentID: linkedPool.environmentID, environment: .daily,
                             host: PrivateFiles.fingerprint("local", linked.owner), account: linked.account,
                             accountID: linked.id, at: time, monitorOnly: true)
        }
        try monitor.commit { $0.accounts[0].readFailed = true }
        guard monitor.mainGuard?.isMonitor == true, monitor.book.accounts[0].readFailed,
              monitor.mainGuard?.permitsPhoneSwitch == false else { throw Failure("read-only main guard") }
        monitor.home()
        guard let originalBinding = monitor.mainGuard else { throw Failure("missing monitor") }
        let idle = DemoData.profile("空闲主窗口", remaining: 90, now: time, pool: linkedPool.id)
        monitor.book.accounts.append(idle)
        guard !monitor.chooseMainTurns([], for: idle, binding: originalBinding), monitor.current == .home else {
            throw Failure("idle guard switch opened a confirmation page")
        }
        try monitor.recordMainSwitch(originalBinding, to: idle)
        guard monitor.mainGuard?.accountID == idle.id, monitor.mainGuard?.isMonitor == true else {
            throw Failure("idle main account switch changed observation privileges")
        }
        print("PASS idle main launch skips confirmation with and without a guard, preserving monitor permissions")
        print("PASS linked-account monitoring without phone or rotation privileges")
        print("PASS main selection, ownership, discovery and revocation")
        print("PASS email labels, isolated retries, identity loss, fresh guard selection, no sign-in and scoped handoff")
    }

    static func checkLoginRecovery() async throws {
        let model = try PanelModel(demo: true)
        model.load(.empty)
        model.addAccount()
        model.push(.webCredentials(nil))
        let login = try WebLogin(email: "fixture@example.com", password: "fixture-password",
                                 verification: "012345", allowTemporary: true)
        try model.authorizeWebLogin(login)
        await model.operation?.value
        guard model.current == .home, let added = model.book.accounts.first, added.openLoginOnExpiry == true,
              !String(decoding: try JSONEncoder().encode(model.book), as: UTF8.self).contains("fixture-password")
        else { throw Failure("password route storage") }
        model.addAccount()
        model.push(.webCredentials(nil))
        try model.authorizeWebLogin(login)
        await model.operation?.value
        guard model.current == .home, model.book.accounts.count == 1,
              model.book.accounts.first?.id == added.id else { throw Failure("matched login must reuse original ID") }
        model.operationMenu = .account(added.id)
        model.runOperation(.webCredentials, on: .account(added.id))
        guard model.current == .webCredentials(added.id) else { throw Failure("password editor") }
        model.forgetWebLogin(added)
        guard model.current == .home, model.book.accounts.first?.openLoginOnExpiry == false
        else { throw Failure("forget credentials") }
        model.load(.empty)
        model.addAccount()
        model.signIn(openOnExpiry: true)
        await model.operation?.value
        let original = model.book.accounts[0]
        let epoch = model.connectionEpoch
        guard original.openLoginOnExpiry == true else { throw Failure("login recovery opt-in") }
        try model.recordReadFailure(CodexIssue.timeout, for: original, epoch: epoch, at: model.now)
        guard model.expiredLogins.isEmpty else { throw Failure("network error requested login") }
        try model.recordReadFailure(CodexIssue.login, for: original, epoch: epoch, at: model.now)
        model.addAccount()
        model.recoverExpiredLogin()
        guard model.expiredLogins.contains(original.id), model.operation == nil else { throw Failure("covered dialog") }
        model.back()
        model.recoverExpiredLogin()
        await model.operation?.value
        let restored = model.book.accounts[0]
        guard model.book.accounts.count == 1, restored.id == original.id, !restored.needsLogin,
              !restored.readFailed, model.expiredLogins.isEmpty else { throw Failure("login recovery") }
        try model.recordReadFailure(CodexIssue.identity, for: restored, epoch: epoch, at: model.now)
        guard model.expiredLogins.isEmpty else { throw Failure("identity mismatch requested login") }
        model.operationMenu = .account(original.id)
        model.runOperation(.autoLogin, on: .account(original.id))
        guard model.book.accounts[0].openLoginOnExpiry == false else { throw Failure("login recovery opt-out") }
    }

    static func checkClient() async throws {
        try await checkLoginRecovery()
        let model = try PanelModel(demo: true)
        model.load(.overview)
        guard let task = model.visibleTasks.first,
            model.guardQuota(task).remaining == 49,
            model.guardQuota(task).tip == "运行中 · 可用额度 49%\n5 小时平均剩余 76%　周平均剩余 54%",
            GuardRing.clock(-1) == "00:00:00", GuardRing.clock(96_502) == "26:48:22",
            GuardRing.clock(360_005) == "100:00:05"
        else { throw Failure("guard duration and quota ring") }
        let idlePool = try model.book.create(name: "暂无会话")
        let started = model.now - 600
        try model.journal.update {
            try $0.bindCodex(pool: idlePool.id, environment: .isolated(UUID()), host: "fixture", account: "fixture", at: started)
        }
        let granted = model.journal.state.guards[idlePool.id]?.granted
        guard model.conversations(in: idlePool.id).isEmpty, model.codexStatus(idlePool) == .observing,
            GuardElapsedTime.seconds(since: granted, at: model.now) == 600,
            GuardElapsedTime.seconds(since: granted, at: model.now + 1) == 601
        else { throw Failure("pool guard duration requires a session or stops before the next observation") }
        try model.journal.update { $0.revokeCodex(idlePool.id) }
        let pool = model.book.pools[0]
        model.search = "工作 B"
        guard model.poolQuota(pool).remaining == model.guardQuota(task).remaining,
              model.poolQuota(pool).tip.contains("76%"), model.poolQuota(pool).tip.contains("54%")
        else { throw Failure("merged quota tip") }
        var account = model.book.accounts[1]
        let quotas = model.accountQuota(account)
        guard let weekly = quotas.last?.window, let reset = weekly.reset,
            quotas.map(\.window.minutes) == [300, 10080], quotas.map(\.summary.value) == ["70%", "16%"],
            quotas.last?.reset == model.clock(reset) + " 重置", quotas.first?.reset != quotas.last?.reset
        else { throw Failure("separate account quota windows") }
        account.history.append(.init(account: account.account, checked: model.now, windows: [weekly], allowed: true))
        guard model.accountQuota(account).map(\.window) == [weekly] else { throw Failure("weekly-only quota") }
        model.search = ""
        model.book.accounts[0].readFailed = true
        let partial = model.poolQuota(pool)
        guard partial.remaining == 16, partial.tip.contains("1 个账号暂无有效读数，未计入平均值"),
            model.guardQuota(task).remaining == 16,
            model.guardQuota(task).tip == "运行中 · 可用额度 16%\n5 小时平均剩余 70%　周平均剩余 16%",
            model.book.members(pool.id).count == 2
        else { throw Failure("partial pool quota") }
        model.book.accounts[1].needsLogin = true
        guard model.poolQuota(pool).value == "—", model.guardQuota(task).remaining == nil,
            model.guardQuota(task).tip == "运行中 · 额度未知"
        else { throw Failure("stale quota ring") }
        model.book.accounts[0].readFailed = false
        model.book.accounts[1].needsLogin = false
        guard model.poolQuota(pool).remaining == 49, model.guardQuota(task).remaining == 49,
            !model.poolQuota(pool).tip.contains("暂无有效读数")
        else { throw Failure("recovered pool quota") }
        print("PASS partial, unknown and recovered pool and guard quotas, elapsed time over 24 hours and hover text")
        model.load(.overview)
        guard model.visibleAccounts == model.book.accounts, !model.visibleAccounts.contains(where: { $0.id == model.daily?.id }) else {
            throw Failure("implicit daily row in accounts")
        }
        model.load(.empty)
        let keyPool = try model.book.create(name: "API Key")
        model.addAccount()
        model.push(.importKey(json: true))
        model.addKey("", json: true)
        guard let key = model.book.accounts.first, key.source == .apiKey else { throw Failure("demo key import") }
        model.move(key.id, to: keyPool.id)
        guard model.poolQuota(keyPool).remaining == nil, model.guardPools.isEmpty,
              model.operations(for: .account(key.id)) == [.removeAccount] else {
            throw Failure("API key used as subscription")
        }
        model.load(.choose)
        let choice = model.book.pools[0]
        guard model.projectGroups.map(\.name) == ["IdeaLoom", "LongRun"],
              model.projectGroups.map({ $0.tasks.count }) == [1, 2],
              model.poolQuota(choice).tip.contains("5 小时平均剩余  76%"),
              model.poolQuota(choice).tip.contains("周平均剩余  54%")
        else { throw Failure("project grouping and pool averages") }
        model.book.accounts[0].readFailed = true
        guard model.poolQuota(choice).tip.contains("5 小时平均剩余  70%"),
              model.poolQuota(choice).tip.contains("周平均剩余  16%") else { throw Failure("partial window averages") }
        model.load(.waterfall)
        model.search = "LongRun"
        guard model.visibleTasks.count == 3 else { throw Failure("project filter") }
        model.load(.attention)
        guard let daily = model.daily, model.nextReset?.profile.id == daily.id,
            model.visibleTasks.count == 3,
            GuardStatus.activeUnverified.lane == .other,
            GuardStatus.resting.lane == .other,
            GuardStatus.missingProof.lane == .attention
        else { throw Failure("board default and lane classification") }
        for filter in [TaskFilter.active, .quota, .attention] {
            model.taskFilter = filter
            guard model.visibleTasks.count == 1, model.visibleTasks.first?.status.lane == filter
            else { throw Failure("board filter") }
        }
        model.search = "发布账号"
        guard model.visibleTasks.count == 1 else { throw Failure("board source search") }
        model.taskFilter = .all
        model.search = "  idealoom "
        guard model.visibleTasks.map(\.title) == ["IdeaLoom 重构"] else { throw Failure("board title search") }
        model.daily?.readFailed = true
        guard model.nextReset?.profile.id == model.book.accounts[3].id else { throw Failure("invalid next reset") }
        model.select(.pools)
        model.search = "夜间"
        guard model.poolAccounts.count == 2 else { throw Failure("board pool search") }
        model.book.accounts[0].readFailed = true
        model.accountFilter = .unknown
        guard model.poolAccounts.map(\.id) == [model.book.accounts[0].id] else { throw Failure("unknown filter") }
        model.accountFilter = .usable
        guard model.poolAccounts.map(\.id) == [model.book.accounts[1].id] else { throw Failure("usable filter") }
        model.now += 3600
        guard model.nextReset == nil, model.poolAccounts.isEmpty else { throw Failure("expired quotas") }
        print("PASS task and pool filters, source search, lane classification and fresh reset times")
        model.load(.accounts)
        let a = model.book.accounts[3]
        let first = model.book.pools[0].id
        let second = model.book.pools[1].id
        let original = model.drag(a)
        guard !model.accept([original], into: UUID()),
            !model.accept([original, original], into: first),
            !model.accept([AccountDrag(session: UUID(), id: a.id, original: nil)], into: first),
            model.accept([original], into: first), model.book.members(first).count == 3,
            !model.accept([original], into: second)
        else { throw Failure("drag validation") }
        let assigned = model.drag(model.book.accounts[3])
        guard model.accept([assigned], into: first), model.lastMove?.from == nil, model.lastMove?.to == first,
            model.accept([assigned], into: second), model.book.members(second).count == 2
        else { throw Failure("move") }
        model.book.accounts[3].name = "新名称"
        model.undoMove()
        guard model.book.accounts[3].name == "新名称", model.book.accounts[3].poolID == first,
            model.accept([model.drag(model.book.accounts[3])], into: nil), model.book.accounts[3].poolID == nil
        else { throw Failure("undo and unassign") }
        model.newPoolForAccount(a.id)
        model.candidateName = "  文档  "
        model.savePool(nil)
        guard model.page == .pools, let created = model.book.pool(model.spotlight), created.name == "文档",
            model.book.members(created.id).map(\.id) == [a.id]
        else { throw Failure("create for account") }
        model.push(.deletePool(created.id))
        model.deletePool(created.id)
        guard model.page == .pools, model.book.pool(created.id) == nil, model.book.accounts[3].poolID == nil,
            model.lastMove == nil
        else { throw Failure("delete without account loss") }
        print("PASS local account transfer, wrong destination, stale drag, move, undo, unassign, create and delete")

        model.load(.overview)
        let firstWindow = model.window
        let active = model.book.pools[0]
        let destination = model.book.pools[1]
        let before = model.conversations
        guard let daily = model.daily, let running = firstWindow, !model.accept([model.drag(daily)], into: active.id),
            !model.move(running, to: destination.id), model.window == firstWindow, model.windowPoolID == active.id,
            model.conversations == before
        else { throw Failure("window reassigned") }
        model.editPool(active)
        model.candidateName = destination.name
        model.savePool(active.id)
        guard model.current == .poolName(active.id), model.book.pool(active.id) == active else {
            throw Failure("duplicate changed original")
        }
        model.candidateName = "夜间测试"
        model.savePool(active.id)
        model.select(.accounts)
        model.search = "夜间测试"
        guard model.visibleAccounts.count == 2, model.visibleAccounts.first?.poolID == active.id else {
            throw Failure("renamed pool search")
        }
        model.select(.accounts, unassigned: true)
        guard model.visibleAccounts.count == 2 else { throw Failure("unassigned filter") }
        model.push(.deletePool(active.id))
        model.deletePool(active.id)
        guard model.visibleAccounts.count == 2, model.window == running, model.windowPoolID == active.id, model.book.pool(active.id) != nil,
            model.conversations == before, model.lastMove == nil
        else { throw Failure("delete active pool") }
        model.closeDemoWindow()
        model.startOrReturn(pool: destination.id)
        model.newPool()
        model.candidateName = "窗口备选"
        model.savePool(nil)
        guard let newID = model.spotlight, model.page == .pools,
            model.book.pool(newID)?.name == "窗口备选",
            model.move(model.book.accounts[3].id, to: newID), model.current == .home
        else {
            throw Failure("create inside scope")
        }
        model.beginGuard(pool: newID)
        model.launch()
        await model.operation?.value
        guard model.window == model.book.accounts[3].id, model.windowPoolID == newID else {
            throw Failure("wrong launch account")
        }
        model.beginGuard(pool: newID)
        guard model.current == .home, model.windowPoolID == newID else {
            throw Failure("duplicate Codex guard")
        }
        model.beginGuard()
        guard model.current == .choose else { throw Failure("guard Codex choices") }
        model.addNewCodexGuard()
        guard model.current == .scope else { throw Failure("new Codex scope") }
        model.home()
        model.load(.groups)
        model.beginGuard(pool: model.book.pools.first?.id)
        guard model.current == .scope, model.selectedPoolID == model.book.pools.first?.id else {
            throw Failure("guard defaults to pool")
        }
        model.home()
        print("PASS search, filter, rename, active task preserved, pool preselection and shared environment guard")
    }
}

extension PanelReview {
    static func checkServices() async throws {
        let model = try PanelModel(demo: true)
        model.load(.empty)
        let task = try model.book.create(name: "独立任务")
        let a = try model.book.create(name: "模拟 A")
        let b = try model.book.create(name: "模拟 B")
        let main = try model.service(a.id)
        let auxiliary = try model.service(b.id)
        defer { model.stopAllServices() }
        do { _ = try model.service(UUID()); throw Failure("missing pool API") } catch PoolIssue.unknown {}
        let mixed = DemoData.profile("同池守护", remaining: 50, now: model.now, pool: a.id)
        let apiMember = DemoData.profile("API 账号", remaining: 70, now: model.now, pool: b.id)
        model.book.accounts.append(mixed)
        model.book.accounts.append(apiMember)
        guard main.address == nil, model.book.members(task.id).isEmpty else {
            throw Failure("guard became API source")
        }
        for pool in [a, b] {
            model.select(.pools)
            model.toggleAPI(pool.id)
            guard model.current == .startAPI(pool.id), !model.activeAPIs.contains(pool.id) else {
                throw Failure("service started without risk confirmation")
            }
            model.confirmStartAPI(pool.id)
            await model.operation?.value
        }
        guard let aKey = main.secret, let bKey = auxiliary.secret, aKey != bKey,
            let aURL = main.address, let bURL = auxiliary.address, aURL != bURL,
            model.activeAPIs == [a.id, b.id], model.book.members(a.id).contains(mixed)
        else { throw Failure("independent API launch") }
        model.beginGuard(pool: a.id)
        guard model.current == .home, model.freePools.isEmpty else { throw Failure("API guard") }
        model.select(.pools)
        model.movePool(a.id, to: b.id)
        guard model.book.pools.last?.id == a.id, model.book.members(a.id) == [mixed],
            main.secret == aKey, main.address == aURL, auxiliary.address == bURL
        else {
            throw Failure("reordering changed API or guard membership")
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.connectionProxyDictionary = [:]
        let client = URLSession(configuration: config)
        defer { client.invalidateAndCancel() }
        func submit(_ address: String, key: String) async throws -> Int {
            guard let url = URL(string: address + "/responses"), url.host == "127.0.0.1" else {
                throw Failure("local only")
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["model": "longrun-mock", "input": "test"])
            let (_, reply) = try await client.data(for: request)
            guard let http = reply as? HTTPURLResponse else { throw Failure("missing HTTP status") }
            return http.statusCode
        }
        model.select(.tasks)
        let window = ClientWindow(model: model)
        window.close()
        guard try await submit(aURL, key: bKey) == 401, try await submit(aURL, key: aKey) == 200,
            model.book.members(a.id) == [mixed], model.book.members(b.id) == [apiMember]
        else { throw Failure("isolated mock traffic") }
        model.push(.deletePool(a.id))
        model.deletePool(a.id)
        guard model.book.pool(a.id)?.id == a.id, main.address == aURL else { throw Failure("deleted running API") }
        model.home()
        model.rotateKey(a.id)
        guard main.secret != aKey, auxiliary.secret == bKey, try await submit(bURL, key: bKey) == 200
        else { throw Failure("key isolation") }
        model.toggleAPI(a.id)
        model.push(.deletePool(a.id))
        model.deletePool(a.id)
        guard model.book.pool(a.id) == nil, main.secret == nil,
            model.activeAPIs == [b.id], auxiliary.secret == bKey, try await submit(bURL, key: bKey) == 200,
            model.book.members(b.id) == [apiMember]
        else { throw Failure("stop isolation") }
        model.book.accounts[1].readFailed = true
        guard try await submit(bURL, key: bKey) == 429 else { throw Failure("stale API quota") }
        guard model.move(mixed.id, to: b.id), try await submit(bURL, key: bKey) == 200,
              model.move(mixed.id, to: nil), model.move(apiMember.id, to: nil),
              auxiliary.address == nil, model.activeAPIs.isEmpty else { throw Failure("live API membership") }
        model.stopAllServices()
        guard auxiliary.secret == nil, model.services.isEmpty, model.activeAPIs.isEmpty else {
            throw Failure("mock shutdown")
        }
        print(
            "PASS two simultaneous local mock APIs: separate ports, keys, members, close, reset, stop, deletion and shutdown"
        )
    }
}

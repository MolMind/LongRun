import Foundation
import LongRunCore
import LongRunAPI
import LongRunCodex

enum DemoScenario: String, CaseIterable {
    case empty, overview, waterfall, choose, scope, groupScope, groups, members, accounts, waiting, weekly, attention, uncertain,
        outcomes, api, apiOnly
    var name: String {
        switch self {
        case .empty: "首次使用"
        case .overview: "守护概览"
        case .waterfall: "多项目守护"
        case .choose: "守护对话"
        case .scope: "选择资源池"
        case .groupScope: "新建守护"
        case .groups: "资源池总览"
        case .members: "移入账号"
        case .accounts: "账号管理"
        case .waiting: "额度中断"
        case .weekly: "周额度不足"
        case .attention: "需要处理"
        case .uncertain: "发送待确认"
        case .outcomes: "确认续跑"
        case .api: "本机 API"
        case .apiOnly: "仅使用模拟 API"
        }
    }
}

enum DemoData {
    static func profile(
        _ name: String, remaining: Double, now: Date, resetHour: Double = 3, week: Double = 64, pool: UUID? = nil
    ) -> Profile {
        let key = UUID().uuidString
        var profile = Profile(owner: key, account: key, name: name, poolID: pool)
        let initial = Calendar.current.startOfDay(for: now) + resetHour * 3600
        let reset = initial > now ? initial : now + 18000
        let weekly = Calendar.current.startOfDay(for: now) + 2 * 86400 + 3 * 3600
        for i in [2, 1, 0] {
            let windows: [QuotaWindow] = [
                .init(id: "short", minutes: 300, remaining: min(100, remaining + Double(i) * 2), reset: reset),
                .init(id: "week", minutes: 10080, remaining: min(100, week + Double(i) * 2), reset: weekly),
            ]
            profile.history.append(
                Reading(
                    account: key, checked: now - Double(i) * 600, windows: windows, allowed: remaining > 0 && week > 0))
        }
        return profile
    }
    static func task(_ name: String, profile: Profile, daily: Bool, status: GuardStatus, project: String = "LongRun") -> Conversation {
        let target = Target(
            environment: daily ? .daily : .isolated(profile.id), host: "demo",
            account: profile.account, workspace: PrivateFiles.fingerprint(project), thread: UUID().uuidString)
        return Conversation(target: target, title: name, status: status, project: project)
    }
}

@MainActor final class DemoHost: GuardProvider {
    let task: Conversation
    let date: Date
    var receipt: UUID?
    var dropConnectionAfterStart = false
    init(_ task: Conversation, at date: Date) { self.task = task; self.date = date }
    func current(_ target: Target) async throws -> Observation {
        Observation(
            target: target, turn: receipt == nil ? "failed" : "new",
            activity: receipt == nil ? .exhausted(willRetry: false, terminal: true) : .running,
            time: receipt == nil ? date - 7200 : date, input: .clear,
            settings: "fixture", revision: "original", receipt: receipt)
    }
    func quota(_ target: Target) async throws -> Reading {
        .init(
            account: target.account, checked: date,
            windows: [
                .init(id: "s", minutes: 300, remaining: 100, reset: date + 18000),
                .init(id: "w", minutes: 10080, remaining: 50, reset: date + 86400),
            ], allowed: true)
    }
    func startIfUnchanged(_ action: Continuation) async throws {
        guard action.target == task.target, action.revision == "original", receipt == nil else {
            throw StorageError.invalid
        }
        receipt = action.id
        if dropConnectionAfterStart { throw URLError(.networkConnectionLost) }
    }
}

extension PanelModel {
    func load(_ scene: DemoScenario) {
        guard demo, busy == nil else { return }
        select(.tasks)
        lastMove = nil
        pendingGuard = nil
        scenario = scene
        book = Book()
        foregroundAccount = nil
        openAccountIDs = []
        launchingAccountIDs = []
        window = nil
        daily = nil
        windowPoolID = nil
        selectedCodexID = nil
        selectedMainCodex = false
        connectionEpoch = UUID()
        refreshingQuotaIDs = []
        selectedPoolID = nil
        conversations = []
        guardCandidates = []
        try? journal.update { $0 = WatchState() }
        stopAllServices()
        demoClockStart = Date()
        now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 1, minute: 12)) ?? Date()
        if scene == .weekly || scene == .outcomes { now += 7200 }
        let day = Calendar.current.startOfDay(for: now)
        let reset = day + 3 * 3600
        var task: UUID?
        var other: UUID?
        var local: UUID?
        do {
            if [.overview, .attention, .outcomes, .accounts, .groups, .members, .scope, .groupScope, .choose].contains(scene) {
                task = try book.create(name: "夜间任务").id
                other = try book.create(name: "日常开发").id
            }
            if scene == .api || scene == .apiOnly {
                local = try book.create(name: "本机工具").id
                task = local
            }
        } catch { failure(error); return }
        let a = DemoData.profile("工作 A", remaining: 82, now: now, resetHour: 4.5, week: 92, pool: task)
        let b = DemoData.profile("工作 B", remaining: 70, now: now, resetHour: 5, week: 16, pool: task)
        let c = DemoData.profile("开发专用", remaining: 64, now: now, resetHour: 6, week: 78, pool: other)
        let d = DemoData.profile("个人项目", remaining: 35, now: now, resetHour: 3.5, week: 52)
        let e = DemoData.profile("工作室", remaining: 92, now: now, resetHour: 5.5, week: 86)
        let restored = scene == .weekly || scene == .outcomes
        let original = DemoData.profile(
            "个人工作室", remaining: restored ? 100 : 0, now: now,
            resetHour: restored ? 8 : 3, week: scene == .weekly ? 0 : 46)
        let work = DemoData.task("VerseNotch 性能测试", profile: a, daily: false, status: .running, project: "VerseNotch")
        var waiting = DemoData.task("IdeaLoom 重构", profile: original, daily: true, status: .waiting(reset), project: "IdeaLoom")
        switch scene {
        case .empty: break
        case .waterfall:
            let examples: [(project: String, title: String, pool: String, status: GuardStatus, short: Double, week: Double)] = [
                ("IdeaLoom", "整理画布中尚未归类的章节与人物关系", "夜间任务", .waiting(reset), 0, 80),
                ("LongRun", "检查菜单栏交互", "日常开发", .running, 92, 86),
                ("VerseNotch", "确认发布包签名", "发布检查", .approval, 76, 68),
                ("LongRun", "复查账号分组与资源池拖动后的撤销操作", "界面测试", .running, 69, 18),
                ("IdeaLoom", "核对本地作品索引", "资料整理", .resting, 100, 100),
                ("VerseNotch", "分析封面墙滚动性能", "性能分析", .running, 42, 56),
                ("LongRun", "核对深色模式下的窗口布局", "布局检查", .waiting(reset + 3600), 0, 26),
                ("IdeaLoom", "验证离线编辑", "离线测试", .completed, 41, 7),
            ]
            for (index, example) in examples.enumerated() {
                do {
                    let id = try book.create(name: example.pool).id
                    let member = DemoData.profile("工作 " + String(index + 1), remaining: example.short, now: now,
                                                  week: example.week, pool: id)
                    book.accounts.append(member)
                    if index == 6 {
                        book.accounts.append(DemoData.profile("备用", remaining: 20, now: now, pool: id))
                    }
                    conversations.append(DemoData.task(example.title, profile: member, daily: false,
                                                       status: example.status, project: example.project))
                } catch { failure(error); return }
            }
        case .overview, .attention, .outcomes:
            daily = original; book.accounts = [a, b, c, d, e]; window = a.id; foregroundAccount = a.id; windowPoolID = task
            conversations = [work, waiting]
            guardCandidates = [
                DemoData.task("检查版本记录", profile: original, daily: true, status: .observing),
                DemoData.task("整理章节目录", profile: original, daily: true, status: .observing, project: "IdeaLoom"),
                DemoData.task("优化菜单栏布局", profile: original, daily: true, status: .observing)
            ]
            if let extra = try? book.create(name: "发布检查") {
                let reviewer = DemoData.profile("发布账号", remaining: 59, now: now, resetHour: 8, pool: extra.id)
                book.accounts.append(reviewer)
                if scene == .attention {
                    conversations.append(DemoData.task("整理发布说明", profile: reviewer, daily: false, status: .answer))
                }
            }
            if scene == .outcomes { conversations[1].status = .running; conversations[1].resumed = reset }
        case .choose:
            book.accounts = [a,b,c]
            daily = original
            guardCandidates = [waiting, DemoData.task("验证资源池排序", profile: original, daily: true, status: .running),
                               DemoData.task("精简守护页面", profile: original, daily: true, status: .observing)]
            push(.choose)
        case .scope, .groupScope, .groups, .members, .accounts:
            book.accounts = [a, b, c, d, e]
            for i in book.accounts.indices {
                book.accounts[i].email = "studio.\(i + 1)@example.com"
            }
            selectedPoolID = task
            if scene == .groups {
                page = .pools
            } else if scene == .members, let task {
                page = .pools
                push(.addMember(task))
            } else if scene == .accounts {
                for i in book.accounts.indices {
                    book.accounts[i].cockpitSubscription = Subscription(
                        plan: ["Plus", "Pro", "Plus", "Pro", "Plus"][i],
                        until: now + [745200, 1800000, 68400, 1296000, 259200][i])
                }
                foregroundAccount = a.id
                page = .accounts
            } else {
                push(.scope)
            }
        case .waiting, .weekly, .uncertain:
            daily = original
            if let pool = try? book.create(name: "夜间任务") {
                book.accounts = [DemoData.profile("工作 A", remaining: 0, now: now, pool: pool.id)]
            }
            if scene == .weekly {
                waiting.status = .waiting(reset + 2 * 86400); waiting.note = "周额度仍不足"
            }
            if scene == .uncertain {
                waiting.status = .uncertain; waiting.note = "连接中断，不会重发"; daily?.readFailed = true;
            }
            conversations = [waiting]
        case .api, .apiOnly:
            if let local {
                book.accounts = [a,b]
                page = .pools
                if scene == .apiOnly {
                    if snapshot { activeAPIs.insert(local) } else { toggleAPI(local) }
                }
            }
        }
        let durations: [TimeInterval] = [8374, 2893, 1385, 4261, 96502, 672, 19432, 11509]
        for (i, item) in conversations.enumerated() {
            let start = now - durations[i % durations.count]
            if i < book.pools.count {
                try? journal.update { try $0.bind(item.target, to: book.pools[i].id, at: start) }
            } else {
                try? journal.update { $0.grant(item.target, at: start) }
            }
        }
        didChange?()
    }

    func demoWindow(_ choice: Profile, pool: UUID) throws {
        guard demo else { return }
        let task = DemoData.task("独立窗口测试", profile: choice, daily: false, status: .running)
        try journal.update {
            try $0.bindCodex(
                pool: pool, environmentID: book.pool(pool)?.environmentID, environment: .isolated(choice.id), host: "demo",
                account: choice.account,
                accountID: choice.id, at: grantTime)
            try $0.attach(task.target, to: pool, at: grantTime)
        }
        window = choice.id
        windowPoolID = pool
        conversations.append(task)
    }

    func demoResume(_ task: Conversation) {
        guard demo, case .waiting(let reset) = task.status else { return }
        perform("正在核对原对话") { [self] in
            let date = reset ?? now + 3600
            let host = DemoHost(task, at: date)
            try await GuardLoop(journal: journal).check(task.target, with: host) { date }
            guard let record = journal.state.records[task.id], let confirmed = record.lastConfirmed,
                let index = conversations.firstIndex(where: { $0.id == task.id })
            else { return }
            conversations[index].status = record.status
            conversations[index].resumed = confirmed
            conversations[index].note = nil
            now = confirmed
            if task.target.environment == .daily {
                daily?.history.append(
                    Reading(
                        account: task.target.account, checked: now,
                        windows: [
                            .init(id: "s", minutes: 300, remaining: 100, reset: date + 18000),
                            .init(id: "w", minutes: 10080, remaining: 50, reset: date + 86400),
                        ], allowed: true))
            }
            home()
        }
    }
}

extension DemoData {
    static func statistics(_ date: Date, _ offset: Int) -> ReviewDay {
        var day = ReviewDay(date: date)
        var usage = GuardUsage()
        let count = [12, 23, 17, 9, 26, 32, 18, 8, 10, 14, 24, 28, 19, 11][offset]
        usage.requests = count
        usage.seconds = count * 417
        usage.tokens = count * (1278 + (offset * 367) % 1311)
        usage.disconnects = offset % 3 + 1
        usage.unknown = offset == 2 ? 1 : 0
        day.usage = usage
        day.interruptions = count % 3
        day.confirmed = offset == 0 ? 0 : day.interruptions
        day.approvals = count % 2
        day.answers = offset % 4 == 0 ? 1 : 0
        day.unverified = offset == 1 ? 1 : 0
        day.uncertain = offset == 0 ? 1 : 0
        day.identityChanged = offset == 4 ? 1 : 0
        if offset < 4 {
            var events = [ReviewEvent]()
            for kind in ReviewKind.allCases {
                for _ in 0..<day.count(kind) {
                    let index = events.count
                    events.append(ReviewEvent(time: date - Double(1800 - index * 251), kind: kind,
                                              main: index.isMultiple(of: 2), reference: index.isMultiple(of: 2) ? "a534c8" : "b719cd"))
                }
            }
            day.events = events
        }
        return day
    }
}

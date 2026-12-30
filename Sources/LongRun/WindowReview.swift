import AppKit
import LongRunCore
import SwiftUI

extension PanelReview {
    static func render(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let extra = [
            "pairingCode", "menu", "menu-pinned", "menu-tip", "menu-empty", "menu-stress", "menu-compact", "menu-api", "menu-contrast",
            "guardActive", "movedMembers", "emptyPools", "createTask", "createAPI", "duplicate", "addMember", "move",
            "delete", "accountActions", "settings", "compactSettings",
            "search", "contrast", "compact", "compactTasks", "compactAPI", "compactScope", "compactLogin",
            "login", "stopGuard", "poolActions", "poolTip", "accountTip", "quotaRefresh", "removeAccount", "taskDetail",
            "resetKey", "noSource", "stale", "stress", "nonstandard",
            "createForAccount", "emptyTask", "emptyAccounts", "compactMemberList", "compactPool", "noPools",
            "longNames", "boardList", "quotaDetail", "apiBoard", "poolFilter", "filteredTasks", "compactBoard",
            "extraPools", "boardStale", "compactOverview", "compactWelcome", "otherStatus", "noMatches", "boardNoPools",
            "crows", "compactCrows",
            "meadow", "compactMeadow", "daisy", "compactDaisy",
            "iMiss", "compactIMiss",
            "kon", "compactKon", "makima", "compactMakima", "blossom", "compactBlossom",
            "skins", "compactSkins", "dragonDetail", "compactDragonDetail", "smash", "compactSmash", "eclipse", "compactEclipse", "eyes", "compactEyes", "limitless", "compactLimitless",
            "statistics", "compactStatistics", "emptyStatistics", "taskSearch", "hoverTip", "dragPool", "dragAccount",
            "incidentList", "compactEventList", "compactIncidentLast", "emptyEventList",
            "ringTip", "compactRings", "ringLimits", "compactScenarios", "compactActions",
            "compactWebCredentials", "webCredentials", "compactKey", "keyImport", "tokenImport", "filterOptions", "mixedAccounts", "menu-long",
        ]
        for dark in [false, true] {
            for label in DemoScenario.allCases.map(\.rawValue) + extra {
                try autoreleasepool {
                    let contrast = label.contains("contrast")
                    let appearance = NSAppearance(
                        named: contrast
                            ? (dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua)
                            : (dark ? .darkAqua : .aqua))
                    NSApp.appearance = appearance
                    let panel = try PanelModel(demo: true, snapshot: true)
                    panel.load(DemoScenario(rawValue: label) ?? .empty)
                    try arrange(panel, label: label)
                    let name = label + (dark ? "-dark" : "-light")
                    let window: NSWindow
                    let contents: NSView
                    let scale: Int
                    if label.hasPrefix("menu") {
                        let tip = label == "menu-tip" ? panel.guardedPools.first.map { panel.poolQuota($0).tip } : nil
                        let hosting = NSHostingView(rootView: Panel(model: panel, pinned: label == "menu-pinned")
                            .environment(\.previewTip, tip))
                        window = NSWindow(
                            contentRect: NSRect(x: 0, y: 0, width: Panel.width, height: Panel.maxHeight), styleMask: .borderless,
                            backing: .buffered, defer: false)
                        window.isReleasedWhenClosed = false
                        window.contentView = hosting
                        window.appearance = appearance
                        hosting.appearance = appearance
                        let size = hosting.fittingSize
                        guard size.width == Panel.width,
                              (78...min(Panel.maxHeight, panel.screenHeight)).contains(ceil(size.height)) else {
                            throw Failure("\(name) size \(size), limit \(panel.screenHeight)")
                        }
                        let actual = CGSize(width: Panel.width, height: ceil(size.height))
                        window.setContentSize(actual)
                        hosting.frame = CGRect(origin: .zero, size: actual)
                        contents = hosting
                        scale = 2
                    } else {
                        let size = label.hasPrefix("compact") ? ClientWindow.smallest : ClientWindow.initialSize
                        var tip = label == "hoverTip" ? "新建资源池  ⌘N" : nil
                        if label == "ringTip", let task = panel.visibleTasks.first {
                            tip = panel.guardQuota(task).tip
                        }
                        if label == "poolTip" { tip = panel.poolQuota(panel.book.pools[0]).tip }
                        if label == "accountTip" { tip = panel.accountQuota(panel.book.accounts[0]).first?.summary.tip }
                        window = ClientWindow(model: panel, size: size, highContrast: contrast, previewTip: tip)
                        window.appearance = appearance
                        guard let view = window.contentView, let frame = view.superview, frame.bounds.size == size
                        else {
                            throw Failure("\(name) client frame \(window.frame.size)")
                        }
                        contents = frame
                        scale =
                            [
                                "empty", "attention", "accounts", "groups", "overview", "quotaDetail", "hoverTip",
                                "dragPool", "dragAccount", "waterfall",
                            ].contains(label)
                            ? 2 : 1
                    }
                    defer { window.close() }
                    contents.layoutSubtreeIfNeeded()
                    let bounds = contents.bounds
                    guard
                        let bitmap = NSBitmapImageRep(
                            bitmapDataPlanes: nil, pixelsWide: Int(bounds.width) * scale,
                            pixelsHigh: Int(bounds.height) * scale, bitsPerSample: 8, samplesPerPixel: 4,
                            hasAlpha: true,
                            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
                    else { throw Failure("image") }
                    bitmap.size = bounds.size
                    contents.cacheDisplay(in: bounds, to: bitmap)
                    guard let data = bitmap.representation(using: .png, properties: [:]) else { throw Failure(name) }
                    try data.write(to: folder.appending(path: name + ".png"))
                    print(name, Int(bounds.width), Int(bounds.height))
                }
            }
        }
    }

    private static func arrange(_ panel: PanelModel, label: String) throws {
        switch label {
        case "statistics", "compactStatistics": panel.load(.attention); panel.select(.statistics)
        case "incidentList", "compactEventList", "compactIncidentLast", "emptyEventList":
            if label != "emptyEventList" { panel.load(.attention) }
            panel.select(.statistics)
            panel.push(.events(label == "compactEventList" ? .distribution : .incidents, 7))
            if label == "compactIncidentLast" { panel.eventListing.go(to: panel.eventListing.pages) }
        case "smash", "compactSmash": panel.select(.skins); panel.skins.open(.whale); panel.skins.apply()
        case "crows", "compactCrows": panel.select(.skins); panel.skins.open(.crows); panel.skins.apply()
        case "meadow", "compactMeadow": panel.select(.skins); panel.skins.open(.meadow); panel.skins.apply()
        case "daisy", "compactDaisy": panel.select(.skins); panel.skins.open(.daisy); panel.skins.apply()
        case "iMiss", "compactIMiss": panel.select(.skins); panel.skins.open(.iMiss); panel.skins.apply()
        case "kon", "compactKon": panel.select(.skins); panel.skins.openID("Kon"); panel.skins.apply()
        case "makima", "compactMakima": panel.select(.skins); panel.skins.openID("Makima"); panel.skins.apply()
        case "blossom", "compactBlossom": panel.select(.skins); panel.skins.openID("Blossom"); panel.skins.apply()
        case "limitless", "compactLimitless": panel.select(.skins); panel.skins.open(.limitless); panel.skins.apply()
        case "eyes", "compactEyes": panel.select(.skins); panel.skins.open(.eyes); panel.skins.apply()
        case "eclipse", "compactEclipse": panel.select(.skins); panel.skins.open(.eclipse); panel.skins.apply()
        case "dragonDetail", "compactDragonDetail": panel.select(.skins); panel.skins.open(.dragon)
        case "skins", "compactSkins": panel.select(.skins); panel.skins.apply()
        case "emptyStatistics": panel.select(.statistics)
        case "pairingCode":
            panel.load(.overview)
            panel.push(.pairing)
            let sample = "longrun://pair?relay=https%3A%2F%2Fexample.invalid&invite=preview-only&digest=abcdefghijklmnopqrstuvwxyz01234567890123456789"
            panel.pairingImage = PairingQRCode.image(for: sample, size: 244)
            guard panel.pairingImage != nil else { throw Failure("pairing QR generation") }
        case "settings", "compactSettings":
            panel.load(.overview)
            panel.notificationsEnabled = true
            panel.operationMenu = .more
        case "compactScenarios": panel.load(.overview); panel.operationMenu = .scenarios
        case "compactActions":
            panel.load(.accounts); panel.operationMenu = panel.book.accounts.last.map { .account($0.id) }
        case "compactKey", "keyImport", "tokenImport":
            panel.load(.accounts); panel.addAccount(); panel.push(.importKey(json: label == "tokenImport"))
        case "filterOptions": panel.load(.groups); panel.operationMenu = .accounts
        case "mixedAccounts":
            panel.load(.accounts)
            panel.book.accounts[2].source = .linkedCodex
            panel.book.accounts[2].name = "本机账号"
            panel.book.accounts[3].readFailed = true
            panel.book.accounts[4].source = .apiKey
            panel.book.accounts[4].email = nil
            panel.book.accounts[4].cockpitSubscription = nil
            panel.book.accounts[4].history = UsageHistory()
            panel.book.accounts[4].name = "API Key 1"
        case "menu-long": panel.load(.waterfall)
        case "menu", "menu-pinned", "menu-tip", "menu-contrast": panel.load(.overview)
        case "menu-api", "compactAPI": panel.load(.apiOnly)
        case "menu-stress", "menu-compact", "stress", "compact", "compactTasks":
            panel.load(.attention)
            if label == "menu-compact" { panel.screenHeight = 385 }
            if label == "compact" || label == "stress" { panel.select(.accounts) }
            for index in 0..<15 {
                let account = DemoData.profile(
                    "测试长账号名称与键盘焦点 \(index)", remaining: 45, now: panel.now, pool: panel.book.pools.first?.id)
                panel.book.accounts.append(account)
                try panel.book.create(name: "长名称压力测试资源池 \(index)")
            }
            panel.book.accounts[0].name = String(repeating: "工作室", count: 10)
            panel.conversations.append(
                DemoData.task(
                    String(repeating: "很长的任务标题", count: 6),
                    profile: panel.book.accounts[0], daily: false, status: .missingProof))
        case "compactOverview", "ringTip": panel.load(.overview)
        case "compactRings": panel.load(.waterfall)
        case "ringLimits":
            panel.load(.waterfall)
            panel.book.accounts[1].readFailed = true
            panel.conversations = [1, 4, 0].map { panel.conversations[$0] }
        case "boardList": panel.load(.attention)
        case "filteredTasks": panel.load(.attention); panel.taskFilter = .quota
        case "otherStatus": panel.load(.attention); panel.conversations[0].status = .activeUnverified
        case "noMatches": panel.load(.overview); panel.search = "没有这个任务"
        case "quotaDetail":
            panel.load(.groups)
            panel.openAccount(panel.book.accounts[0])
        case "hoverTip": panel.load(.groups)
        case "dragPool", "dragAccount":
            panel.load(.groups)
            let pool = panel.book.pools[0].id
            let moving = label == "dragPool"
            panel.motion.item = moving ? .pool(panel.book.pools[1].id) : .account(panel.drag(panel.book.accounts[3]))
            panel.motion.location = CGPoint(x: 503, y: moving ? 178 : 337)
            panel.motion.target = .lane(pool)
        case "apiBoard": panel.load(.api)
        case "boardStale":
            panel.load(.groups)
            panel.book.accounts[0].readFailed = true
            panel.book.accounts[3].needsLogin = true
        case "poolFilter": panel.load(.groups); panel.search = "夜间"
        case "compactBoard", "extraPools":
            panel.load(.groups)
            try panel.book.create(name: "文档整理")
            try panel.book.create(name: "待使用")
            try panel.book.create(name: String(repeating: "长名称", count: 10))
            panel.book.accounts[0].name = String(repeating: "测试", count: 15)
        case "contrast": panel.load(.accounts)
        case "compactScope": panel.load(.scope)
        case "webCredentials", "compactWebCredentials":
            panel.load(.accounts); panel.addAccount(); panel.push(.webCredentials(nil))
        case "login", "compactLogin": panel.load(.accounts); panel.addAccount()
        case "createForAccount":
            panel.load(.accounts)
            panel.newPoolForAccount(panel.book.accounts[3].id)
            panel.candidateName = "周末项目"
        case "emptyAccounts": panel.select(.accounts)
        case "emptyTask", "compactMemberList":
            panel.load(.accounts)
            panel.newPool()
            panel.candidateName = "待安排"
            panel.savePool(nil)
            if label == "compactMemberList", let id = panel.spotlight { panel.push(.addMember(id)) }
        case "compactPool":
            panel.load(.groups)
            let index = panel.book.accounts.count - 1
            if let reading = panel.book.accounts[index].current(at: panel.now) {
                panel.book.accounts[index].history.append(.init(account: reading.account, checked: panel.now,
                    windows: reading.windows.filter { $0.minutes == 10080 }, allowed: reading.allowed))
            }
        case "taskSearch": panel.load(.attention); panel.search = "loom"
        case "noPools", "boardNoPools":
            panel.load(.accounts)
            for pool in panel.book.pools { try panel.book.delete(pool.id) }
            if label == "boardNoPools" { panel.select(.pools) }
        case "longNames":
            panel.load(.groups)
            try panel.book.rename(panel.book.pools[0].id, to: String(repeating: "临时任务", count: 8))
            panel.book.accounts[0].name = String(repeating: "专用账号", count: 8)
            panel.move(panel.book.accounts[1].id, to: nil)
        case "stopGuard":
            panel.load(.overview)
            if let task = panel.conversations.first { panel.requestStop(task) }
        case "poolActions", "poolTip":
            panel.load(.groups)
            if label == "poolActions" { panel.operationMenu = .pool(panel.book.pools[0].id) }
        case "accountTip": panel.load(.accounts)
        case "guardActive": panel.load(.overview); panel.beginGuard()
        case "movedMembers":
            panel.load(.groups)
            let id = panel.book.pools[0].id
            panel.push(.addMember(id))
            panel.move(panel.book.accounts[3].id, to: id)
            panel.move(panel.book.accounts[2].id, to: id)
        case "emptyPools": panel.select(.pools)
        case "createAPI": panel.load(.api); panel.push(.startAPI(panel.book.pools[0].id))
        case "createTask", "duplicate":
            panel.load(.groups)
            panel.newPool()
            panel.candidateName = label == "duplicate" ? "夜间任务" : "文档整理"
        case "addMember", "delete":
            panel.load(.groups)
            let id = panel.book.pools[0].id
            panel.push(label == "addMember" ? .addMember(id) : .deletePool(id))
        case "quotaRefresh", "removeAccount", "accountActions", "move", "search", "stale", "nonstandard":
            panel.load(.accounts)
            let account = panel.book.accounts[0]
            switch label {
            case "move": _ = panel.accept([panel.drag(panel.book.accounts[3])], into: panel.book.pools[1].id)
            case "accountActions": panel.operationMenu = .account(account.id)
            case "search": panel.search = "夜间"
            case "quotaRefresh":
                panel.book.accounts[1].readFailed = true
                panel.book.accounts[2].history = UsageHistory()
                panel.refreshingQuotaIDs = Set(panel.book.accounts.prefix(3).map(\.id))
            case "stale":
                panel.book.accounts[0].readFailed = true
                panel.book.accounts[1].needsLogin = true
            case "nonstandard":
                panel.book.accounts[0].history.append(
                    Reading(
                        account: account.account, checked: panel.now,
                        windows: [
                            QuotaWindow(
                                id: "extra", minutes: 120, remaining: 12.5, reset: panel.now + 7200, category: "模型")
                        ], allowed: true))
            default:
                panel.push(.remove(account.id))
            }
        case "resetKey": panel.load(.apiOnly); panel.push(.resetKey(panel.book.pools[0].id))
        case "taskDetail": panel.load(.waiting); panel.push(.task(panel.conversations[0].id))
        case "noSource":
            panel.newPool()
            panel.candidateName = "本机开发"
            panel.savePool(nil)

        default: break
        }
    }
}

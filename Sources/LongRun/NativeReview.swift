import AppKit
import LongRunCore
import SwiftUI

extension PanelReview {
    /// Isolated, transparent windows receive events directly. No global input,
    /// foreground activation, login, notification, or system clipboard access.
    static func checkNativeClient() async throws {
        let mark = MenuApplication.statusImage(.idle, angle: 0)
        guard mark.isTemplate, mark.size == NSSize(width: 21, height: 21), !LongRunMark.image.isTemplate else {
            throw Failure("menu and client marks")
        }
        for size in [ClientWindow.smallest, CGSize(width: Panel.width, height: 130)] {
            let bounds = CGRect(origin: .zero, size: size)
            let tip = CGSize(width: 236, height: 52)
            for corner in [CGPoint.zero, CGPoint(x: size.width - 25, y: size.height - 25)] {
                let target = CGRect(origin: corner, size: CGSize(width: 25, height: 25))
                let origin = TipPlacement.origin(target: target, size: tip, bounds: bounds)
                let bubble = CGRect(origin: origin, size: tip)
                guard bounds.contains(bubble), !bubble.intersects(target) else { throw Failure("clipped tooltip") }
            }
        }
        print("PASS custom tooltip placement in compact window and menu")
        let model = try PanelModel(demo: true)
        model.load(.empty)
        let client = ClientWindow(model: model)
        let hosting = NSHostingView(rootView: Panel(model: model))
        let menu = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: Panel.width, height: Panel.maxHeight), styleMask: .borderless,
            backing: .buffered, defer: false)
        menu.contentView = hosting
        for view in [client, menu] {
            view.isReleasedWhenClosed = false
            view.ignoresMouseEvents = true
            view.alphaValue = 0
            view.orderBack(nil)
        }
        defer {
            model.stopAllServices()
            client.close()
            menu.close()
        }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(82))
            let size = hosting.fittingSize
            guard size.width == Panel.width, (78...Panel.maxHeight).contains(size.height) else {
                throw Failure("summary size \(size)")
            }
            menu.setContentSize(size)
            hosting.frame = CGRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()
            client.contentView?.layoutSubtreeIfNeeded()
        }
        func click(_ x: CGFloat, _ top: CGFloat, summary: Bool = false, count: Int = 1) async throws {
            let window = summary ? menu : client
            let point = CGPoint(x: x, y: window.frame.height - top)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard
                    let event = NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: count, pressure: 1)
                else { throw Failure("mouse event") }
                window.sendEvent(event)
            }
            try await settle()
        }
        func key(_ value: String, code: UInt16, command: Bool = false) async throws {
            guard
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero,
                    modifierFlags: command ? .command : [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: client.windowNumber, context: nil, characters: value,
                    charactersIgnoringModifiers: value,
                    isARepeat: false, keyCode: code)
            else { throw Failure("key event") }
            if command {
                guard NSApp.mainMenu?.performKeyEquivalent(with: event) == true else {
                    throw Failure("shortcut " + value)
                }
            } else {
                client.sendEvent(event)
            }
            try await settle()
        }
        client.installMenus()
        var pins = 0
        var returns = 0
        model.pinMenu = { pins += 1 }
        model.unpinMenu = { returns += 1 }
        var opens = 0
        model.openClient = {
            opens += 1
            client.orderBack(nil)
        }
        try await settle()
        try await click(Panel.width - 26, 22, summary: true)
        guard pins == 1 else { throw Failure("pin button") }
        hosting.rootView = Panel(model: model, pinned: true)
        try await settle()
        let summarySize = menu.frame.size
        try await click(Panel.width - 122, 22, summary: true)
        guard menu.frame.size == summarySize else { throw Failure("opacity tip resized summary") }
        try await click(Panel.width - 130, 78, summary: true)
        guard model.panelOpacity < 1, menu.frame.size == summarySize else { throw Failure("interactive opacity tip") }
        try await click(Panel.width - 26, 22, summary: true)
        guard returns == 1, model.book.accounts.isEmpty else { throw Failure("return to menu") }
        hosting.rootView = Panel(model: model)
        try await settle()
        let savedOpacity = model.panelOpacity
        try await click(Panel.width - 90, 22, summary: true)
        try await click(Panel.width - 130, 78, summary: true)
        guard model.panelOpacity == savedOpacity else { throw Failure("menu changed desktop opacity") }
        model.panelOpacity = 1
        try await checkDesktopSummary(model)
        try await click(389, 380)
        guard model.current == .home, model.page == .tasks else { throw Failure("empty guard page") }
        try await key("n", code: 45, command: true)
        guard model.current == .poolName(nil) else { throw Failure("new pool shortcut") }
        try await key("\u{1b}", code: 53)
        guard model.current == .home else { throw Failure("creation escape") }
        let originalFrame = client.frame
        try await click(493, 14, count: 2)
        try await Task.sleep(for: .milliseconds(400))
        guard client.frame != originalFrame else { throw Failure("double-click zoom") }
        try await click(493, 14, count: 2)
        try await Task.sleep(for: .milliseconds(400))
        guard client.frame == originalFrame else { throw Failure("double-click restore") }
        try await key("3", code: 20, command: true)
        try await click(1098, 60)
        guard model.current == .poolName(nil) else { throw Failure("create from board") }
        model.candidateName = "独立 API"
        try await settle()
        try await key("\r", code: 36)
        guard model.page == .pools, let api = model.book.pool(model.spotlight), api.name == "独立 API",
            model.activeAPIs.isEmpty
        else {
            throw Failure("confirm by return")
        }
        model.book.accounts.append(DemoData.profile("API 账号", remaining: 80, now: model.now, pool: api.id))
        try await settle()
        guard let frame = model.motion.frames[.lane(api.id)] else { throw Failure("API lane") }
        try await click(frame.maxX - 33, frame.maxY - 24)
        guard model.current == .startAPI(api.id), model.activeAPIs.isEmpty else { throw Failure("API risk") }
        try await key("\u{1b}", code: 53)
        guard model.activeAPIs.isEmpty else { throw Failure("cancel API") }
        try await click(frame.maxX - 33, frame.maxY - 24)
        model.confirmStartAPI(api.id)
        await model.operation?.value
        try await settle()
        guard model.page == .pools, model.activeAPIs.contains(api.id) else { throw Failure("native start API") }
        try await click(frame.maxX - 33, frame.maxY - 24)
        guard model.activeAPIs.isEmpty else { throw Failure("native stop API") }
        try await key("2", code: 19, command: true)
        guard model.page == .accounts else { throw Failure("accounts shortcut") }
        try await key("1", code: 18, command: true)
        guard model.page == .tasks else { throw Failure("tasks shortcut") }
        try await key("4", code: 21, command: true)
        guard model.page == .statistics else { throw Failure("statistics shortcut") }
        try await Task.sleep(for: .milliseconds(420))
        try await click(43, 404)
        guard model.page == .pools else { throw Failure("sidebar pools \(model.page)") }
        try await click(485, 124)
        guard model.page == .pools else { throw Failure("header navigated") }
        try await click(480, 728)
        try await click(115, 61)
        guard model.page == .pools else { throw Failure("back to board") }
        try await click(1098, 60)
        guard model.current == .poolName(nil) else { throw Failure("create menu") }
        try await click(689, 430)
        guard model.book.pools.count == 1, model.book.pools[0].id == api.id else { throw Failure("blank name") }
        model.candidateName = "新建测试"
        try await settle()
        try await click(689, 430)
        guard model.page == .pools, let created = model.book.pool(model.spotlight), created.name == "新建测试" else {
            throw Failure("create confirm")
        }
        try await click(1092, 124)
        guard model.current == .addMember(created.id) else { throw Failure("add to empty pool") }
        model.home()
        try await settle()
        model.newPool()
        model.candidateName = "第三个池"
        model.savePool(nil)
        try await Task.sleep(for: .milliseconds(650))
        guard let newest = model.spotlight, newest == model.book.pools.last?.id,
            let lane = model.motion.frames[.lane(newest)], lane.width > 350,
            abs(lane.maxX - (client.frame.width - 20)) < 3
        else { throw Failure("new pool spotlight and scroll") }
        print("PASS newly created pool remains on board and scrolls into view")
        model.book.accounts.removeAll { $0.name == "API 账号" }
        try await click(43, 332)
        guard model.page == .accounts else { throw Failure("sidebar accounts") }
        try await click(1111, 71)
        guard model.current == .credentials else { throw Failure("add account") }
        try await click(590, 306)
        await model.operation?.value
        try await settle()
        guard model.current == .home, model.book.accounts.count == 1, model.window == nil else {
            throw Failure("mock login")
        }
        func accountButton(_ index: Int, offset: CGFloat) async throws {
            let id = model.book.accounts[index].id
            guard let rect = model.motion.frames[.account(id)], !rect.isEmpty else { throw Failure("account card missing") }
            try await click(rect.maxX - 28 - offset, rect.minY + 34)
        }
        try await click(257, 165)
        guard model.current == .home else { throw Failure("account row should not expand") }
        guard let linked = model.book.accounts.first, linked.source == .linkedCodex else {
            throw Failure("local account method")
        }
        try await accountButton(0, offset: 0)
        guard model.operationMenu == .account(linked.id) else { throw Failure("account menu") }
        try await key("\u{F700}", code: 126)
        try await key("\r", code: 36)
        guard model.current == .remove(linked.id) else { throw Failure("account menu keyboard removal confirmation") }
        try await key("\u{1b}", code: 53)
        try await accountButton(0, offset: 0)
        try await click(334, 230)
        guard model.operationMenu == nil else { throw Failure("outside action menu") }
        try await click(1111, 71)
        try await click(590, 418)
        guard model.current == .importKey(json: true) else { throw Failure("JSON import option") }
        try await key("\u{1b}", code: 53)
        try await click(590, 480)
        guard model.current == .importKey(json: false) else { throw Failure("API Key option") }
        try await click(688, 433)
        guard model.current == .home, model.book.accounts.last?.source == .apiKey else {
            throw Failure("demo key did not add")
        }
        try await click(1111, 71)
        try await click(590, 354)
        await model.operation?.value
        try await settle()
        guard model.book.accounts.count == 3, model.current == .home else { throw Failure("web route") }
        print("PASS native add methods, account operations and outside dismissal")
        model.load(.accounts)
        try await settle()
        try await checkDrop(client, model: model)
        try await settle()
        try await click(485, 124)
        guard model.page == .pools else { throw Failure("pool title") }
        try await click(730, 124)
        guard model.operationMenu == .pool(model.book.pools[0].id) else { throw Failure("pool menu") }
        try await key("\u{1b}", code: 53)
        guard model.operationMenu == nil else { throw Failure("pool menu escape") }
        try await click(730, 124)
        try await click(731, 170)
        guard model.current == .poolName(model.book.pools[0].id) else { throw Failure("pool rename") }
        try await key("\u{1b}", code: 53)
        try await click(699, 124)
        guard model.current == .addMember(model.book.pools[0].id) else { throw Failure("add member") }
        let destination = model.book.pools[0].id
        try await click(731, 296)
        guard model.current == .addMember(destination), model.book.members(destination).count == 3
        else { throw Failure("choose member") }
        try await click(731, 342)
        guard model.current == .addMember(destination), model.book.members(destination).count == 4
        else { throw Failure("second quick move") }
        try await click(731, 342)
        try await click(747, 553)
        guard model.current == .home, model.book.members(destination).count == 3 else { throw Failure("finish moves") }
        print("PASS repeated member moves and in-place restore")
        let undoItem = NSApp.mainMenu?.items.first(where: { $0.title == "编辑" })?.submenu?.items.first
        guard let undoItem, client.validateMenuItem(undoItem) else { throw Failure("undo availability") }
        let field = NSTextView(frame: .zero)
        field.allowsUndo = true
        client.contentView?.addSubview(field)
        guard client.makeFirstResponder(field), client.validateMenuItem(undoItem),
            undoItem.title == "撤销账号移动"
        else { throw Failure("empty editor captured move undo") }
        field.insertText("查找", replacementRange: NSRange(location: 0, length: 0))
        try await settle()
        guard client.validateMenuItem(undoItem), undoItem.title == "撤销", model.lastMove != nil else {
            throw Failure("text undo priority")
        }
        try await key("z", code: 6, command: true)
        guard field.string.isEmpty, model.lastMove != nil else { throw Failure("unexpected move during text undo") }
        client.makeFirstResponder(nil)
        field.removeFromSuperview()
        model.newPool()
        try await settle()
        guard !client.validateMenuItem(undoItem) else { throw Failure("move undo inside a modal") }
        try await key("\u{1b}", code: 53)
        try await key("z", code: 6, command: true)
        guard model.book.members(model.book.pools[0].id).count == 2 else { throw Failure("native undo") }
        try await key("1", code: 18, command: true)
        try await click(1100, 61)
        guard model.current == .choose else { throw Failure("Codex choices") }
        model.addNewCodexGuard()
        guard model.current == .scope, model.selectedPoolID == model.book.pools[0].id
        else { throw Failure("scope preselection") }
        model.home()
        model.load(.overview)
        try await settle()
        let previous = model.book
        let tasks = model.conversations
        let guarded = model.window
        model.select(.accounts)
        try await settle()
        model.book.accounts[1].readFailed = true
        let pendingAccount = model.book.accounts[1]
        try await click(284, 61)
        guard model.syncingAccounts, model.refreshingQuotaIDs.contains(pendingAccount.id), model.busy == nil,
            model.book.accounts[1] == pendingAccount
        else { throw Failure("account sync replaced the cached reading while loading") }
        let refreshDeadline = Date() + 2
        while model.syncingAccounts && Date() < refreshDeadline {
            try await settle()
        }
        guard !model.syncingAccounts, model.refreshingQuotaIDs.isEmpty,
            model.book.accounts[1].current(at: model.now) != nil
        else { throw Failure("account sync did not publish a fresh reading") }
        print("PASS account sync button, cached reading during refresh and result publication")
        try await accountButton(1, offset: 70)
        guard model.foregroundAccount == previous.accounts[0].id, model.launchingAccountIDs.isEmpty,
            model.independentLaunchBlock(previous.accounts[1]) != nil
        else { throw Failure("guarded pool account launched independently") }
        let firstWindow = previous.accounts[3].id
        let secondWindow = previous.accounts[4].id
        try await accountButton(3, offset: 70)
        try await accountButton(4, offset: 70)
        guard model.launchingAccountIDs == [firstWindow, secondWindow],
            model.independentLaunchBlock(previous.accounts[3]) != nil,
            model.independentLaunchBlock(previous.accounts[4]) != nil
        else { throw Failure("independent launches did not keep separate pending states") }
        let launchDeadline = Date() + 2
        while !model.launchingAccountIDs.isEmpty && Date() < launchDeadline { try await settle() }
        guard model.launchingAccountIDs.isEmpty, model.openAccountIDs.isSuperset(of: [firstWindow, secondWindow]),
            model.window == guarded, model.conversations == tasks, model.book == previous
        else { throw Failure("parallel account launches changed the guarded window") }
        try await accountButton(1, offset: 35)
        guard model.current == .home, let reading = previous.accounts[1].history.last else {
            throw Failure("missing credits must disable reset")
        }
        model.book.accounts[1].history.append(Reading(
            account: reading.account, checked: reading.checked, windows: reading.windows, allowed: reading.allowed,
            resetCredits: 2))
        try await settle()
        try await accountButton(1, offset: 35)
        guard model.current == .resetQuota(previous.accounts[1].id) else { throw Failure("reset icon") }
        model.back()
        model.book = previous
        model.select(.tasks)
        try await settle()
        print("PASS launch and reset controls, switching preserves the guarded window")
        client.close()
        try await settle()
        guard !client.isVisible, model.conversations == tasks else { throw Failure("close window") }
        try await click(150, 102, summary: true)
        guard !client.isVisible, opens == 0 else { throw Failure("read-only summary") }
        try await click(Panel.width - 58, 22, summary: true)
        guard opens == 1, client.isVisible else {
            throw Failure("reopen through menu")
        }
        try await click(361, 233)
        guard let guardedPool = model.book.pool(model.journal.state.records[tasks[0].id]?.poolID),
            model.current == .poolEnvironment(guardedPool.id) else {
            throw Failure("open Codex by clicking guard card: \(model.page) \(model.current) \(client.frame.size)")
        }
        try await key("\u{1b}", code: 53)
        guard model.current == .home else { throw Failure("escape from board detail") }
        guard let daily = model.daily else { throw Failure("missing reset account") }
        model.push(.quota(daily.id))
        guard model.current == .quota(daily.id) else { throw Failure("reset detail") }
        try await key("\u{1b}", code: 53)
        guard model.current == .home else { throw Failure("escape from quota detail") }
        model.requestStopCodex(guardedPool.id)
        guard model.current == .stopGuard("codex:" + guardedPool.id.uuidString) else { throw Failure("stop Codex prompt") }
        model.back()
        guard model.current == .home else { throw Failure("cancel Codex stop") }
        model.requestStopCodex(guardedPool.id)
        model.confirmStop("codex:" + guardedPool.id.uuidString)
        guard model.current == .home, !model.guardedPool(guardedPool.id),
            !model.conversations.contains(where: { model.journal.state.records[$0.id]?.poolID == guardedPool.id })
        else { throw Failure("revoke Codex") }
        print("PASS pool-level Codex guard, confirmation and full-environment stop")
        model.load(.overview)
        client.setContentSize(ClientWindow.smallest)
        try await settle()
        guard let compactDaily = model.daily else { throw Failure("compact reset account") }
        model.push(.quota(compactDaily.id))
        guard model.current == .quota(compactDaily.id) else { throw Failure("compact reset detail") }
        model.back()
        // The compact toolbar is intentionally exercised through the same action
        // used by the button. Its width can move the hit target as the copy changes.
        model.beginGuard()
        guard model.current == .choose else { throw Failure("compact toolbar") }
        model.addNewCodexGuard()
        guard model.current == .scope else { throw Failure("compact Codex scope") }
        try await key("\u{1b}", code: 53)
        print("PASS B5 menu template, compact reset card and compact guard action")
        print(
            "PASS guard cards, API pool, native shortcuts for creation, escape, return, navigation and undo, double-click zoom and restore, pool navigation and mock API risk confirmation"
        )
        print(
            "PASS SwiftUI window clicks for empty state, pool creation, accounts, membership, scope, close and reopen via read-only menu"
        )
    }

    private static func checkDesktopSummary(_ model: PanelModel) async throws {
        let area = CGRect(x: -1280, y: -80, width: 1280, height: 800)
        let placed = DesktopSummary.fitted(CGRect(x: 5000, y: -1000, width: Panel.width, height: 200),
                                           size: .init(width: Panel.width, height: 360), in: area)
        guard area.contains(placed), placed.width == Panel.width, placed.height == 360 else {
            throw Failure("floating summary offscreen")
        }
        let screen = NSScreen.main
        let panel = DesktopSummary(model: model, frame: screen?.visibleFrame ?? area, screen: screen)
        defer { panel.close() }
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0
        panel.orderBack(nil)
        try await Task.sleep(for: .milliseconds(110))
        let initial = panel.frame
        guard panel.level == .floating, panel.isVisible, !panel.canBecomeKey, !panel.canBecomeMain,
              !panel.hidesOnDeactivate, panel.isFloatingPanel, panel.styleMask.contains(.nonactivatingPanel),
              panel.collectionBehavior.contains(.canJoinAllSpaces), initial.width == Panel.width,
              (100...Panel.maxHeight).contains(initial.height) else { throw Failure("desktop summary setup \(initial)") }
        model.load(.overview)
        try await Task.sleep(for: .milliseconds(180))
        guard panel.frame.maxY == initial.maxY, panel.frame.height > initial.height,
              panel.frame.height <= model.screenHeight else { throw Failure("desktop resize \(initial) to \(panel.frame)") }
        model.load(.empty)
        try await Task.sleep(for: .milliseconds(160))
        guard panel.frame == initial else { throw Failure("desktop shrink") }
        panel.orderOut(nil)
        guard !panel.isVisible else { throw Failure("floating summary remained visible") }
        print("PASS menu pin and return, non-activating floating panel, resize and display bounds")
    }
}

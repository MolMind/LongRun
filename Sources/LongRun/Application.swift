import AppKit
import Foundation
import LongRunCore
import Network
import LongRunCodex
import SwiftUI
import UserNotifications

@MainActor final class MenuApplication: NSObject, NSApplicationDelegate {
    private let preset: DemoScenario?
    private let audit: Bool
    private var model: PanelModel?
    private var client: ClientWindow?
    private var item: NSStatusItem?
    private let popover = NSPopover()
    private var desktop: DesktopSummary?
    private var desktopFrame: CGRect?
    private let desktopFrameKey = "LongRun.desktopSummaryFrame"
    private let statusTip = StatusTip()
    private let network = NWPathMonitor()
    private var ticker: Task<Void, Never>?
    private var lastIndicator: Indicator?
    private var spinning: Timer?
    private var notificationDelegate: NotificationHandler?
    private var pendingSize = CGSize.zero
    private var userOnline = true
    private var awake = true

    init(preset: DemoScenario?, audit: Bool) {
        self.audit = audit
        self.preset = preset
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let panel: PanelModel
        do {
            panel = try PanelModel(demo: preset != nil)
        } catch StorageError.busy {
            if audit { exit(1) }
            let alert = NSAlert()
            alert.messageText = "LongRun 已在运行"
            alert.informativeText = "请通过菜单栏打开正在运行的版本。切换版本前，请先退出旧版 LongRun。"
            alert.runModal()
            NSApp.terminate(nil)
            return
        } catch {
            if audit { print("No private startup directory"); exit(1) }
            let alert = NSAlert()
            alert.messageText = "无法安全打开 LongRun 数据"
            alert.informativeText = "无法读取本机记录或目录权限不符合要求。原有数据已保留，未启动守护。"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        model = panel
        let updates = ClientUpdate(enabled: !panel.demo && !audit)
        if !panel.demo && !audit {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(codexChanged), name: NSWorkspace.didActivateApplicationNotification, object: nil)
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(codexChanged), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(codexChanged), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
            panel.skins.observeLaunches()
            panel.skins.library.record(.launch)
            if let copy = InstalledCopy.current() {
                panel.skins.library.recordInstallation(copy, automatic: updates.consumeUpdateMarker())
            }
            panel.updateForeground()
            panel.restorePhoneConnections()
        }
        if let preset { panel.load(preset) }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        if let button = item.button { statusTip.attach(to: button, popover: popover) }
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        panel.didChange = { [weak self] in self?.updateIcon() }
        let available = NSScreen.main?.visibleFrame.size ?? ClientWindow.initialSize
        let size = CGSize(
            width: max(860, min(ClientWindow.initialSize.width, available.width - 30)),
            height: max(540, min(ClientWindow.initialSize.height, available.height - 30)))
        let client = ClientWindow(model: panel, size: size, updates: updates)
        self.client = client
        panel.webLogin.host = client
        client.installMenus()
        panel.pinMenu = { [weak self] in self?.pinSummary() }
        panel.unpinMenu = { [weak self] in self?.returnToMenu() }
        panel.openClient = { [weak self] in self?.openClient() }
        panel.notify = { [weak self] notice, target in self?.post(notice, target: target) }
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let host = NSHostingController(
            rootView: Panel(model: panel) { [weak self] size in
                self?.resize(size)
            })
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        updateIcon()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        if audit {
            Task {
                try? await Task.sleep(for: .milliseconds(160))
                let size = host.view.fittingSize
                guard size.width == Panel.width, (120...Panel.maxHeight).contains(size.height), item.button?.image != nil,
                    panel.services.values.allSatisfy({ $0.address == nil }), panel.activeAPIs.isEmpty,
                    client.frame.width >= 860, client.frame.height >= 540,
                    client.contentView != nil, !client.isVisible,
                    panel.demo
                        ? panel.conversations.count == 2
                        : (panel.conversations.isEmpty && panel.book.accounts.isEmpty && panel.window == nil)
                else { print("Startup check failed", size); exit(1) }
                panel.pinMenu?()
                guard let floating = self.desktop, floating.isVisible, floating.level == .floating,
                      !floating.canBecomeKey, !self.popover.isShown else {
                    print("Desktop summary did not take over")
                    exit(1)
                }
                panel.unpinMenu?()
                guard self.desktop == nil, !floating.isVisible, self.popover.contentViewController === host else {
                    print("Desktop summary did not return")
                    exit(1)
                }
                print("PASS pinned desktop and retained menu controller")
                print("PASS menu item and retained management window", panel.demo ? "demo" : "empty", Int(size.height))
                NSApp.terminate(nil)
            }
            return
        }
        DispatchQueue.main.async { [weak self] in self?.openClient() }
        updates.showRequired = { [weak self] in
            self?.returnToMenu()
            self?.openClient()
        }
        updates.start()
        if panel.demo {
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    self?.model?.refreshAPIs()
                    try? await Task.sleep(for: .seconds(10))
                }
            }
            return
        }
        if Bundle.main.bundleIdentifier != nil {
            let handler = NotificationHandler { [weak self] id in
                guard let self, let task = self.model?.conversations.first(where: { $0.id == id }) else { return }
                self.model?.visit(task)
            }
            panel.requestNotifications = { [weak panel] in
                Task {
                    do {
                        let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [
                            .alert
                        ])
                        panel?.flash(granted ? "已允许系统通知。" : "通知已关闭，可在系统设置中开启。")
                    } catch { panel?.flash("无法开启通知，请检查系统设置。") }
                }
            }
            notificationDelegate = handler
            UNUserNotificationCenter.current().delegate = handler
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(woke),
            name: NSWorkspace.didWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(sleeping),
            name: NSWorkspace.willSleepNotification, object: nil)
        network.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in
                guard let self, self.userOnline != online else { return }
                self.userOnline = online
                if online && self.awake { await self.model?.reconnected() } else { self.model?.offline() }
            }
        }
        network.start(queue: DispatchQueue(label: "LongRun.Network"))
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.model?.refreshAPIs()
                if self?.userOnline == true && self?.awake == true {
                    await self?.model?.tick()
                } else {
                    self?.model?.now = Date()
                }
                let active =
                    self?.model?.window != nil || self?.popover.isShown == true || self?.desktop != nil || self?.client?.isVisible == true
                let interval = self?.model?.tickInterval(active: active, at: Date()) ?? 60
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    @objc private func codexChanged(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == Installation.bundleID else { return }
        model?.updateForeground(note.name == NSWorkspace.didActivateApplicationNotification ? app : nil)
        model?.refreshCodexChoices()
        if note.name != NSWorkspace.didActivateApplicationNotification {
            model?.recognizedMain = nil
            Task { [weak self] in await self?.model?.tick(force: true) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let client, !client.updates.replaced else { return .terminateNow }
        if client.updates.phase == .installing { return .terminateCancel }
        guard client.canApplyUpdate, client.updates.phase == .ready else { return .terminateNow }
        client.updates.install(restart: false)
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !audit { openClient() }
        return false
    }

    @objc private func openClient() {
        if popover.isShown { popover.performClose(nil) }
        client?.showClient()
    }

    @objc private func sleeping() { awake = false; model?.offline() }
    @objc private func woke() { awake = true; Task { if userOnline { await model?.reconnected() } } }
    @objc private func displayChanged() {
        lastIndicator = nil
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        updateIcon()
    }

    func applicationWillTerminate(_ notification: Notification) {
        desktop?.close()
        desktop = nil
        model?.webLogin.finish()
        model?.pairingUpdates?.cancel()
        model?.pairingService?.stop()
        model?.operation?.cancel()
        model?.stopAllServices()
        ticker?.cancel()
        network.cancel()
        spinning?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func toggle() {
        statusTip.dismiss()
        if NSApp.currentEvent?.type == .rightMouseUp {
            let menu = NSMenu()
            menu.addItem(withTitle: "打开客户端", action: #selector(openClient), keyEquivalent: "").target = self
            if let client, client.updates.enabled {
                menu.addItem(withTitle: "检查更新…", action: #selector(ClientWindow.checkForUpdates), keyEquivalent: "").target = client
            }
            menu.addItem(.separator())
            menu.addItem(withTitle: "退出 LongRun", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            if let button = item?.button {
                menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
            }
        } else if client?.updates.required == true || client?.updates.phase == .installing {
            openClient()
        } else if let desktop {
            desktop.refit()
            desktop.orderFrontRegardless()
        } else if popover.isShown {
            popover.performClose(nil)
        } else {
            show()
        }
    }

    private func pinSummary() {
        guard desktop == nil, let panel = model, let button = item?.button else { return }
        statusTip.dismiss()
        let saved = Self.savedDesktopFrame()
        let savedScreen = saved.flatMap { frame in NSScreen.screens.first { $0.visibleFrame.intersects(frame) } }
        let screen = savedScreen ?? button.window?.screen ?? NSScreen.main
        if popover.isShown { popover.performClose(nil) }
        let floating = DesktopSummary(model: panel, frame: saved, screen: screen)
        desktop = floating
        floating.refit()
        floating.didMove = { [weak self] frame in
            self?.desktopFrame = frame
            Self.saveDesktopFrame(frame)
        }
        if audit {
            floating.alphaValue = 0
            floating.ignoresMouseEvents = true
            floating.orderBack(nil)
        } else {
            floating.orderFrontRegardless()
        }
    }

    private static func savedDesktopFrame() -> CGRect? {
        let values = UserDefaults.standard.array(forKey: "LongRun.desktopSummaryFrame") as? [Double]
        guard let values, values.count == 4 else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    private static func saveDesktopFrame(_ frame: CGRect) {
        UserDefaults.standard.set([frame.origin.x, frame.origin.y, frame.width, frame.height], forKey: "LongRun.desktopSummaryFrame")
    }

    private func returnToMenu() {
        guard let desktop else { return }
        desktopFrame = desktop.frame
        desktop.orderOut(nil)
        desktop.close()
        self.desktop = nil
        if !audit { show() }
    }

    @objc private func show() {
        guard let button = item?.button, let panel = model, let controller = popover.contentViewController else {
            return
        }
        let height = button.window?.screen?.visibleFrame.height ?? 800
        panel.screenHeight = min(600, max(300, height - 30))
        panel.refreshAPIs()
        if !panel.demo { panel.now = Date() }
        controller.view.layoutSubtreeIfNeeded()
        resize(controller.view.fittingSize)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        updateIcon()
        if userOnline && !panel.demo { Task { await panel.tick() } }
    }

    private func resize(_ size: CGSize) {
        if size.width <= 1 || size.height <= 1 { return }
        let exact = CGSize(width: size.width, height: ceil(size.height))
        guard pendingSize != exact else { return }
        pendingSize = exact
        popover.contentSize = exact
    }

    func updateIcon() {
        guard let model, let button = item?.button else { return }
        let state = model.indicator
        guard state != lastIndicator else { return }
        spinning?.invalidate()
        spinning = nil
        lastIndicator = state
        let label: String
        switch state {
        case .idle: label = "LongRun"
        case .attention: label = "LongRun，需要处理"
        case .waiting: label = "LongRun，等待额度"
        case .running(let attention): label = "LongRun，运行中" + (attention ? "，需要处理" : "")
        }
        button.setAccessibilityLabel(label)
        statusTip.text = label
        button.image = Self.statusImage(state, angle: 0)
        if case .running = state, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let start = ProcessInfo.processInfo.systemUptime
            let timer = Timer(timeInterval: 1.0 / 24, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    let angle = (ProcessInfo.processInfo.systemUptime - start) / 2.4 * 360
                    self?.item?.button?.image = Self.statusImage(state, angle: angle)
                }
            }
            timer.tolerance = 0.005
            RunLoop.main.add(timer, forMode: .common)
            spinning = timer
        }
    }

    static func statusImage(_ state: Indicator, angle: Double) -> NSImage {
        let name: String
        var badge = false
        switch state {
        case .idle: return LongRunMark.template
        case .attention: name = "alert-circle"
        case .waiting: name = "circle-pause"
        case .running(let alert): name = "loader-2"; badge = alert
        }
        let glyph = Tabler.image(name, size: 21, weight: 2.25)
        let mark = Tabler.image("alert-circle", size: 12, weight: 2.6)
        let image = NSImage(size: NSSize(width: 22, height: 22), flipped: false) { rect in
            NSGraphicsContext.saveGraphicsState()
            let transform = NSAffineTransform()
            transform.translateX(by: rect.midX, yBy: rect.midY)
            transform.rotate(byDegrees: -angle)
            transform.concat()
            glyph.draw(in: NSRect(x: -10.5, y: -10.5, width: 21, height: 21))
            NSGraphicsContext.restoreGraphicsState()
            if badge {
                NSColor.clear.setFill()
                NSRect(x: 11, y: 11, width: 11, height: 11).fill(using: .clear)
                mark.draw(in: NSRect(x: 10, y: 10, width: 12, height: 12))
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private func post(_ notice: Notice, target: Target) {
        guard notificationDelegate != nil, model?.demo == false else { return }
        let text: String
        switch notice {
        case .approval: text = "一条对话需要你审批。"
        case .answer: text = "一条对话正在等待你的回答。"
        case .login: text = "请重新登录专用账号。"
        case .uncertain: text = "续跑结果待确认，LongRun 不会重复发送。"
        case .exhausted: text = "当前账号额度已用完，LongRun 会复查。"
        case .manual: text = "额度已恢复，请在任务窗口确认继续。"
        case .completed: text = "Codex 已确认一项受守护任务完成。"
        }
        Task {
            let center = UNUserNotificationCenter.current()
            let status = await center.notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = "LongRun"
            content.body = text
            content.userInfo = ["conversation": target.id]
            try? await center.add(.init(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}

final class NotificationHandler: NSObject, UNUserNotificationCenterDelegate, Sendable {
    private let visit: @MainActor @Sendable (String) -> Void
    init(visit: @escaping @MainActor @Sendable (String) -> Void) { self.visit = visit }
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if let id = response.notification.request.content.userInfo["conversation"] as? String { await visit(id) }
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions
    {
        [.banner, .list]
    }
}

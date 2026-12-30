import AppKit
import SwiftUI
import LongRunCore

/// One client for the entire process. Closing it only hides the management UI.
@MainActor final class ClientWindow: NSWindow {
    static let initialSize = CGSize(width: 1180, height: 760)
    static let smallest = CGSize(width: 860, height: 540)
    let model: PanelModel
    let updates: ClientUpdate

    var canApplyUpdate: Bool {
        model.canApplyUpdate
    }

    private var updateBlocksCommands: Bool {
        updates.phase == .installing || updates.required
    }

    init(
        model: PanelModel, size: CGSize = ClientWindow.initialSize, highContrast: Bool = false,
        previewTip: String? = nil, updates: ClientUpdate = ClientUpdate(enabled: false)
    ) {
        self.model = model
        self.updates = updates
        updates.checkFeedback = { [weak model] message in model?.flash(message) }
        model.checkForUpdates = { [weak updates, weak model] in
            guard let updates else { return }
            if updates.enabled && !updates.phase.showsCard(required: updates.required) {
                model?.flash("正在检查更新…", for: 2)
            }
            updates.check()
        }
        super.init(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        title = model.demo ? "LongRun 演示" : "LongRun"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isReleasedWhenClosed = false
        isRestorable = false
        minSize = Self.smallest
        backgroundColor = .windowBackgroundColor
        let view = NSHostingView(rootView:
            ClientView(model: model, highContrast: highContrast)
                .modifier(UpdateOverlay(updates: updates, model: model))
                .environment(\.previewTip, previewTip))
        view.sizingOptions = []
        contentView = view
        setContentSize(size)
        center()
    }

    @objc func showClient() {
        if isMiniaturized { deminiaturize(nil) }
        makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        model.refreshAPIs()
        if !model.demo {
            model.now = Date()
            Task { await model.tick() }
        }
    }

    override func close() {
        model.cancelWebLogin()
        if model.current == .pairing { model.home() }
        if case .importKey = model.current, model.busy == nil { model.home() }
        super.close()
    }

    override func resignKey() {
        model.operationMenu = nil
        model.motion.cancel()
        super.resignKey()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .scrollWheel
            || event.type == .keyDown
        {
            NotificationCenter.default.post(name: .dismissLongRunTip, object: self)
        }
        if event.type == .keyDown, event.keyCode == 53, model.busy == PanelModel.webLoginTitle {
            model.cancelWebLogin()
            return
        }
        if model.operationMenu != nil {
            if event.type == .scrollWheel || event.type == .rightMouseDown {
                model.operationMenu = nil
            } else if event.type == .keyDown, let target = model.operationMenu {
                let jump = target == .scenarios ? 2 : 1
                switch event.keyCode {
                case 53: model.operationMenu = nil
                case 125: model.moveOperation(jump)
                case 126: model.moveOperation(-jump)
                case 123: model.moveOperation(-1)
                case 124: model.moveOperation(1)
                case 36, 76, 49:
                    if let action = model.operationSelection { model.runOperation(action, on: target) }
                default:
                    model.operationMenu = nil
                    super.sendEvent(event)
                }
                return
            }
        }
        // Keep traffic lights and controls out of the double-click region.
        if event.type == .leftMouseDown, event.clickCount == 2, event.locationInWindow.x > 86,
            event.locationInWindow.y >= frame.height - 34, !styleMask.contains(.fullScreen)
        {
            performZoom(nil)
            return
        }
        if event.type == .keyDown, event.keyCode == 53, model.motion.item != nil {
            model.motion.cancel()
            return
        }
        // A search field behind an overlay can otherwise consume the first Escape.
        // Leave marked text and its candidate window under the input method's control.
        if event.type == .keyDown, event.keyCode == 53, model.current != .home, model.busy == nil,
            (firstResponder as? NSTextView)?.hasMarkedText() != true
        {
            model.back()
            return
        }
        super.sendEvent(event)
    }

    @objc private func createPool() { model.newPool() }
    @objc func checkForUpdates() {
        showClient()
        model.operationMenu = nil
        model.checkForUpdates?()
    }
    private var undoEditor: NSTextView? {
        guard let editor = firstResponder as? NSTextView else { return nil }
        // AppKit can automatically refocus a search field when a page appears.
        // Keep real edits and unfinished input with the text system.
        if model.current == .home && editor.string.isEmpty && !editor.hasMarkedText()
            && editor.undoManager?.canUndo != true
        {
            return nil
        }
        return editor
    }

    @objc private func undoEdit() {
        if let editor = undoEditor {
            editor.undoManager?.undo()
        } else {
            model.undoMove()
        }
    }
    @objc private func redoEdit() { (firstResponder as? NSTextView)?.undoManager?.redo() }
    @objc private func switchPage(_ item: NSMenuItem) {
        guard Page.allCases.indices.contains(item.tag - 1) else { return }
        model.select(Page.allCases[item.tag - 1])
    }
    private var acceptsManagementCommands: Bool {
        !updateBlocksCommands && isVisible && !isMiniaturized && (isKeyWindow || NSApp.keyWindow == nil)
            && model.current == .home && model.busy == nil
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undoEdit):
            if let editor = undoEditor {
                menuItem.title = "撤销"
                return editor.undoManager?.canUndo == true
            }
            menuItem.title = "撤销账号移动"
            return acceptsManagementCommands && model.lastMove != nil
        case #selector(redoEdit):
            return (firstResponder as? NSTextView)?.undoManager?.canRedo == true
        case #selector(createPool), #selector(switchPage(_:)):
            return acceptsManagementCommands
        default: return super.validateMenuItem(menuItem)
        }
    }

    func installMenus() {
        let bar = NSMenu()
        func group(_ title: String) -> NSMenu {
            let item = bar.addItem(withTitle: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            item.submenu = menu
            return menu
        }
        let application = group("LongRun")
        application.addItem(
            withTitle: "关于 LongRun", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: "")
        if updates.enabled {
            application.addItem(withTitle: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: "").target = self
        }
        application.addItem(.separator())
        application.addItem(withTitle: "隐藏 LongRun", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        application.addItem(withTitle: "退出 LongRun", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = group("文件")
        file.addItem(withTitle: "新建资源池…", action: #selector(createPool), keyEquivalent: "n").target = self
        file.addItem(.separator())
        file.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let edit = group("编辑")
        edit.addItem(withTitle: "撤销", action: #selector(undoEdit), keyEquivalent: "z").target = self
        edit.addItem(withTitle: "重做", action: #selector(redoEdit), keyEquivalent: "Z").target = self
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let navigation = group("前往")
        for (index, title) in ["守护任务", "账号", "资源池", "守护统计", "启动皮肤"].enumerated() {
            let item = navigation.addItem(
                withTitle: title, action: #selector(switchPage(_:)), keyEquivalent: String(index + 1))
            item.tag = index + 1
            item.target = self
        }
        let windows = group("窗口")
        windows.addItem(withTitle: "打开客户端", action: #selector(showClient), keyEquivalent: "0").target = self
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windows
    }
}

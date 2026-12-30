import SwiftUI

/// Resolve anchors at the window level so scroll views never clip help text.
private struct TipAnchor {
    let bounds: Anchor<CGRect>
    let text: String
}

private struct TipKey: PreferenceKey {
    static var defaultValue: [TipAnchor] { [] }
    static func reduce(value: inout [TipAnchor], nextValue: () -> [TipAnchor]) {
        value.append(contentsOf: nextValue())
    }
}

extension Notification.Name {
    static let dismissLongRunTip = Notification.Name("LongRun.dismissTip")
}

private struct PreviewTipKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var previewTip: String? {
        get { self[PreviewTipKey.self] }
        set { self[PreviewTipKey.self] = newValue }
    }
}

private struct HoverTip: ViewModifier {
    let text: String
    @State private var hovered = false
    @State private var visible = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.previewTip) private var preview

    func body(content: Content) -> some View {
        content
            .accessibilityHint(Text(text))
            .onHover { inside in
                hovered = inside
                if !inside { visible = false }
            }
            .overlay {
                if hovered && enabled {
                    Color.clear.allowsHitTesting(false)
                        .task {
                            do {
                                try await Task.sleep(for: .milliseconds(420))
                                visible = true
                            } catch { return }
                        }
                        .onReceive(NotificationCenter.default.publisher(for: .dismissLongRunTip)) { _ in hovered = false
                        }
                        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                            hovered = false
                        }
                        .onDisappear { visible = false }
                }
            }
            .anchorPreference(key: TipKey.self, value: .bounds) {
                (visible && hovered || text == preview) && enabled && !text.isEmpty
                    ? [TipAnchor(bounds: $0, text: text)] : []
            }
    }
}

private struct TipLabel: View {
    let text: String
    var body: some View {
        Text(text).font(.label(13)).lineSpacing(3).lineLimit(6)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 13).padding(.vertical, 9)
            .foregroundStyle(Color.inverse)
            .background(Color.ink, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
    }
}

struct TipPlacement: Layout {
    let target: CGRect

    static func origin(target: CGRect, size: CGSize, bounds: CGRect) -> CGPoint {
        let safe = bounds.insetBy(dx: 9, dy: 9)
        let x = max(safe.minX, min(target.midX - size.width / 2, safe.maxX - size.width))
        let below = target.maxY + 9
        let above = target.minY - size.height - 9
        return CGPoint(x: x, y: below + size.height <= safe.maxY ? below : max(safe.minY, above))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let label = subviews.first else { return }
        let fit = ProposedViewSize(width: min(306, bounds.width - 18), height: nil)
        let start = Self.origin(target: target, size: label.sizeThatFits(fit), bounds: bounds)
        label.place(at: start, anchor: .topLeading, proposal: fit)
    }
}

extension View {
    func longTip(_ text: String) -> some View { modifier(HoverTip(text: text)) }

    func operationTip(_ operation: OperationTip) -> some View { longTip(operation.text) }

    func tipLayer(disabled: Bool = false) -> some View {
        overlayPreferenceValue(TipKey.self) { tips in
            GeometryReader { proxy in
                if !disabled,
                    let tip = tips.min(by: {
                        let a = proxy[$0.bounds], b = proxy[$1.bounds]
                        return a.width * a.height < b.width * b.height
                    })
                {
                    TipPlacement(target: proxy[tip.bounds]) { TipLabel(text: tip.text) }
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

enum OperationTip: Hashable {
    case autoLogin, webCredentials, switchMain, renamePool, deletePool, removeAccount, stopGuard, signIn, webLogin, pin, returnToMenu
    case resetKey, copyAddress, copyKey
    case checkUpdates, launchAtLogin, notify, quit, scene(DemoScenario), tasks(TaskFilter), accounts(AccountFilter)
    var isSwitch: Bool { self == .launchAtLogin || self == .notify }

    var title: String {
        switch self {
        case .webCredentials: "账号密码与 2FA"
        case .autoLogin: "失效时打开授权页"
        case .switchMain: "切换主窗口账号"
        case .renamePool: "重命名"
        case .deletePool: "删除资源池"
        case .removeAccount: "移除账号"
        case .stopGuard: "停止守护"
        case .signIn: "重新登录"
        case .webLogin: "网页授权"
        case .pin: "固定到桌面置顶"
        case .returnToMenu: "回到菜单栏"
        case .resetKey: "重置密钥"
        case .copyAddress: "复制地址"
        case .copyKey: "复制密钥"
        case .checkUpdates: "检查更新"
        case .launchAtLogin: "开机自启"
        case .notify: "系统通知"
        case .quit: "退出 LongRun"
        case .scene(let scene): scene.name
        case .tasks(let filter): filter.rawValue
        case .accounts(let filter): filter.rawValue
        }
    }

    var text: String {
        switch self {
        case .webCredentials: "保存、替换或删除此账号的自动登录凭据"
        case .autoLogin: "自动续期失败后打开官方网页，已保存凭据时尝试自动登录"
        case .renamePool: "重命名资源池"
        case .deletePool: "删除资源池，账号移回未分配"
        case .webLogin: "为本机账号开通独立登录"
        case .stopGuard: "停止守护，保留原会话"
        case .resetKey: "重置后旧密钥立即失效"
        case .copyKey: "复制密钥，60 秒后自动清除"
        case .launchAtLogin: "登录 Mac 时自动启动 LongRun"
        default: title
        }
    }

    var symbol: String {
        switch self {
        case .webCredentials: "lock.shield"
        case .switchMain: "arrow.left.arrow.right"
        case .renamePool: "pencil"
        case .deletePool, .removeAccount: "trash"
        case .stopGuard: "stop"
        case .signIn, .webLogin: "person.crop.circle.badge.checkmark"
        case .pin: "layers-selected-bottom"
        case .returnToMenu: "layers-selected"
        case .copyAddress, .copyKey: "doc.on.doc"
        case .resetKey: "key"
        case .checkUpdates: "arrow.clockwise"
        case .launchAtLogin: "power.circle"
        case .notify: "bell"
        case .quit: "power"
        case .autoLogin, .scene, .tasks, .accounts: "checkmark"
        }
    }
}

/// The menu extra/// The menu extra lives outside either SwiftUI tree. Its hint must never take key focus.
@MainActor final class StatusTip: NSObject {
    private weak var button: NSStatusBarButton?
    private weak var popover: NSPopover?
    private var delay: Task<Void, Never>?
    private var panel: NSPanel?
    var text = "" { didSet { dismiss() } }

    func attach(to button: NSStatusBarButton, popover: NSPopover) {
        self.button = button
        self.popover = popover
        button.addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways],
                owner: self, userInfo: nil))
    }

    @objc func mouseEntered(with event: NSEvent) {
        dismiss()
        delay = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(420)) } catch { return }
            self?.present()
        }
    }

    @objc func mouseExited(with event: NSEvent) { dismiss() }

    func dismiss() {
        delay?.cancel()
        delay = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private func present() {
        guard popover?.isShown == false, let button, let window = button.window, let screen = window.screen else {
            return
        }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        guard anchor.contains(NSEvent.mouseLocation) else { return }
        let view = NSHostingView(rootView: TipLabel(text: text).padding(10))
        let size = view.fittingSize
        let rect = CGRect(
            x: max(screen.frame.minX, min(anchor.midX - size.width / 2, screen.frame.maxX - size.width)),
            y: anchor.minY - size.height + 3, width: size.width, height: size.height)
        let hint = NSPanel(
            contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        hint.backgroundColor = .clear
        hint.isOpaque = false
        hint.ignoresMouseEvents = true
        hint.level = .popUpMenu
        hint.contentView = view
        hint.orderFrontRegardless()
        panel = hint
    }
}

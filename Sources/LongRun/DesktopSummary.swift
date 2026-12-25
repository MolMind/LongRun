import AppKit
import SwiftUI

struct PanelDragHandle: NSViewRepresentable {
    final class Handle: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    }

    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ nsView: Handle, context: Context) {}
}

/// Keep this surface separate from the management window and keyboard focus.
/// The top edge stays put when the number of active guards changes.
@MainActor final class DesktopSummary: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    private let model: PanelModel
    private var layingOut = false
    private var initialScreen: NSScreen?
    var didMove: ((CGRect) -> Void)?

    init(model: PanelModel, frame: CGRect?, screen: NSScreen?) {
        self.model = model
        self.initialScreen = screen
        let area = (screen ?? NSScreen.main)?.visibleFrame ?? .zero
        let initial = frame ?? CGRect(
            x: area.maxX - Panel.width - 16, y: area.maxY - 240 - 16, width: Panel.width, height: 240)
        super.init(
            contentRect: initial,
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isRestorable = false
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        hasShadow = true
        backgroundColor = .clear
        animationBehavior = .none
        let host = NSHostingView(
            rootView: Panel(model: model, pinned: true) { [weak self] size in
                self?.fit(size)
            })
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.cornerRadius = 22
        host.layer?.cornerCurve = .continuous
        host.layer?.masksToBounds = true
        contentView = host
        fit(host.fittingSize)
        initialScreen = nil
        NotificationCenter.default.addObserver(
            self, selector: #selector(refit), name: NSWindow.didChangeScreenNotification, object: self)
        NotificationCenter.default.addObserver(
            self, selector: #selector(refit), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(moved), name: NSWindow.didMoveNotification, object: self)
    }

    private var visibleArea: CGRect {
        (initialScreen ?? screen ?? NSScreen.main)?.visibleFrame ?? frame
    }

    @objc func refit() {
        guard !layingOut else { return }
        model.screenHeight = min(600, max(180, visibleArea.height - 24))
        contentView?.layoutSubtreeIfNeeded()
        if let view = contentView { fit(view.fittingSize) }
    }

    @objc private func moved() { didMove?(frame) }

    static func fitted(_ frame: CGRect, size: CGSize, in area: CGRect) -> CGRect {
        let safe = area.insetBy(dx: 8, dy: 8)
        let width = min(size.width, safe.width)
        let height = min(ceil(size.height), safe.height)
        let x = max(safe.minX, min(frame.minX, safe.maxX - width))
        let y = max(safe.minY, min(frame.maxY - height, safe.maxY - height))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func fit(_ size: CGSize) {
        guard !layingOut, size.width > 1, size.height > 1 else { return }
        let updated = Self.fitted(frame, size: size, in: visibleArea)
        guard frame != updated else { return }
        layingOut = true
        setFrame(updated, display: true)
        invalidateShadow()
        layingOut = false
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .scrollWheel || event.type == .leftMouseDown {
            NotificationCenter.default.post(name: .dismissLongRunTip, object: self)
        }
        super.sendEvent(event)
    }
}

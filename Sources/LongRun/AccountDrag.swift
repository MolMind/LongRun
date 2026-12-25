import SwiftUI
import struct LongRunCore.Profile

/// Account moves never leave this window or write data to a pasteboard.
struct AccountDrag: Equatable {
    let session: UUID
    let id: UUID
    let original: UUID?
}

enum AccountTarget: Hashable {
    case lane(UUID?), newButton, newLane
    case account(UUID)
}

enum BoardItem: Equatable {
    case account(AccountDrag)
    case pool(UUID)

    var id: UUID {
        switch self {
        case .account(let drag): drag.id
        case .pool(let id): id
        }
    }
}

private struct TargetFrames: PreferenceKey {
    static var defaultValue: [AccountTarget: CGRect] { [:] }
    static func reduce(value: inout [AccountTarget: CGRect], nextValue: () -> [AccountTarget: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

@MainActor @Observable final class AccountMotion {
    @ObservationIgnored var frames = [AccountTarget: CGRect]()
    var item: BoardItem?
    var location = CGPoint.zero
    var target: AccountTarget?

    func update(_ point: CGPoint) {
        guard item != nil else { return }
        location = point
        let hit = frames.first { $0.value.contains(point) }?.key
        if case .pool(let id) = item {
            if case .lane(let other?) = hit, other != id { target = hit } else { target = nil }
        } else {
            target = hit
        }
    }

    func cancel() {
        guard item != nil else { return }
        item = nil
        target = nil
    }

    func finish(at point: CGPoint, in model: PanelModel) {
        guard let item else { return }
        update(point)
        let destination = target
        cancel()
        switch (item, destination) {
        case (.account(let account), .lane(let id)): model.accept([account], into: id)
        case (.account(let account), .account(let destination)): model.reorderAccount(account, to: destination)
        case (.account(let account), .newLane), (.account(let account), .newButton):
            _ = model.dropToCreate([account])
        case (.pool(let source), .lane(let id?)): model.movePool(source, to: id)
        default: break
        }
    }
}

/// Track only presses that start on a card or column heading. The view stays under the
/// pointer's original mouse-down even as the preview crosses scroll views.
private struct BoardHandle: NSViewRepresentable {
    let model: PanelModel
    let item: BoardItem
    let tap: () -> Void

    func makeNSView(context: Context) -> Handle {
        let handle = Handle(frame: .zero)
        handle.setAccessibilityElement(false)
        handle.setAccessibilityRole(nil)
        return handle
    }

    func updateNSView(_ handle: Handle, context: Context) {
        handle.source = self
    }

    final class Handle: NSView {
        var source: BoardHandle?
        private var press: (start: CGPoint, item: BoardItem)?
        private var dragging = false

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            // Leave secondary clicks and their menus to SwiftUI.
            if let event = NSApp.currentEvent,
                event.type == .rightMouseDown || event.modifierFlags.contains(.control)
            {
                return nil
            }
            return super.hitTest(point)
        }

        override func mouseDown(with event: NSEvent) {
            guard let source, source.model.current == .home, source.model.busy == nil else { return }
            dragging = false
            press = (event.locationInWindow, source.item)
        }

        private func location(_ event: NSEvent) -> CGPoint {
            // The named SwiftUI workspace fills the flipped hosting view.
            window?.contentView?.convert(event.locationInWindow, from: nil) ?? .zero
        }

        override func mouseDragged(with event: NSEvent) {
            guard let source, let press, source.model.current == .home, source.model.busy == nil else { return }
            if !dragging {
                let point = event.locationInWindow
                guard hypot(point.x - press.start.x, point.y - press.start.y) >= 6 else { return }
                dragging = true
                source.model.motion.item = press.item
            }
            source.model.motion.update(location(event))
        }

        override func mouseUp(with event: NSEvent) {
            defer { press = nil; dragging = false }
            guard let source, let press, source.item == press.item else { return }
            if dragging {
                source.model.motion.finish(at: location(event), in: source.model)
            } else if bounds.contains(convert(event.locationInWindow, from: nil)),
                source.model.current == .home, source.model.busy == nil
            {
                source.tap()
            }
        }
    }
}

extension View {
    func movableAccount(_ profile: Profile, in model: PanelModel, tap: @escaping () -> Void) -> some View {
        movable(.account(model.drag(profile)), in: model, tap: tap)
    }

    func movable(_ item: BoardItem, in model: PanelModel, tap: @escaping () -> Void) -> some View {
        overlay {
            BoardHandle(model: model, item: item, tap: tap).accessibilityHidden(true)
        }
        .overlay {
            if model.motion.item == item {
                DragInteractionBeam(cornerRadius: 17)
            }
        }
        .onDisappear {
            if model.motion.item == item { model.motion.cancel() }
        }
    }

    func accountTarget(_ target: AccountTarget) -> some View {
        background {
            GeometryReader { proxy in
                let frame = proxy.frame(in: .named("accountWorkspace"))
                let viewport = proxy.bounds(of: .scrollView)?.offsetBy(dx: frame.minX, dy: frame.minY)
                Color.clear.preference(
                    key: TargetFrames.self, value: [target: viewport.map { frame.intersection($0) } ?? frame])
            }
        }
    }

    func accountWorkspace(_ model: PanelModel) -> some View {
        overlay {
            AccountPreview(model: model).allowsHitTesting(false).accessibilityHidden(true)
        }
        .coordinateSpace(name: "accountWorkspace")
        .onPreferenceChange(TargetFrames.self) { frames in
            model.motion.frames = frames
            if model.motion.item != nil { model.motion.update(model.motion.location) }
        }
        .onChange(of: model.page) { model.motion.cancel() }
        .onChange(of: model.current) { model.motion.cancel() }
        .onChange(of: model.busy) { model.motion.cancel() }
    }
}

/// Neutral drag feedback that keeps the original card readable while a dark,
/// diagonal beam sweeps across the active item.
struct DragInteractionBeam: View {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -1

    var body: some View {
        GeometryReader { proxy in
            let width = max(6, min(10, proxy.size.width * 0.025))
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.ink.opacity(0.045))
                .overlay {
                    Rectangle()
                        .fill(LinearGradient(
                            colors: [.clear, Color.ink.opacity(0.16), Color.ink.opacity(0.72), Color.ink.opacity(0.16), .clear],
                            startPoint: .leading, endPoint: .trailing))
                        .frame(width: width)
                        .rotationEffect(.degrees(24))
                        .offset(x: phase * (proxy.size.width + width * 2))
                        .animation(reduceMotion ? nil : .linear(duration: 1.05).repeatForever(autoreverses: false), value: phase)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(Color.ink.opacity(0.62), lineWidth: 1.25)
                        .shadow(color: Color.ink.opacity(0.52), radius: 8)
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .allowsHitTesting(false)
        .onAppear { if !reduceMotion { phase = 1 } }
    }
}

private struct AccountPreview: View {
    let model: PanelModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let motion = model.motion
        if let item = motion.item {
            GeometryReader { proxy in
                let point = motion.location
                Group {
                    switch item {
                    case .account(let drag):
                        if let profile = model.book.accounts.first(where: { $0.id == drag.id }) {
                            PoolAccountCard(model: model, profile: profile)
                                .face(background: Color.ink.opacity(0.10))
                                .overlay { DragInteractionBeam(cornerRadius: 17) }
                        }
                    case .pool(let id):
                        if let pool = model.book.pool(id) {
                            HStack {
                                Grip()
                                Text(pool.name).font(.heading(16)).lineLimit(1)
                                Spacer()
                                Text("\(model.book.members(id).count)").font(.figure(14))
                            }
                            .padding(16)
                            .background(Color.ink.opacity(0.10), in: RoundedRectangle(cornerRadius: 17))
                            .overlay { DragInteractionBeam(cornerRadius: 17) }
                        }
                    }
                }
                .frame(width: 220)
                .rotationEffect(.degrees(reduceMotion ? 0 : 3))
                .shadow(color: .black.opacity(0.15), radius: 12, y: 5)
                .position(
                    x: min(proxy.size.width - 115, max(115, point.x + 26)),
                    y: min(proxy.size.height - 110, max(100, point.y + 42)))
            }
        }
    }
}

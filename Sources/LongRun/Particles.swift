import SwiftUI

/// Static paths rotate as layers. No per-frame random positions or particle timers.
private struct RingDust: View {
    let moving: Bool
    @State private var turning = false

    private struct Specks: Shape {
        let count: Int
        let size: CGFloat
        let seed: Double

        func path(in rect: CGRect) -> Path {
            let side = min(rect.width, rect.height)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            var path = Path()
            for i in 0..<count {
                let t = Double(i) + seed
                let angle = t * 2.399963 + 0.19 * sin(t * 73.41)
                let radius = side * (0.435 + 0.046 * sin(t * 37.17))
                let r = size * side * (1 + 0.25 * cos(t * 16.21))
                let x = center.x + cos(angle) * radius
                let y = center.y + sin(angle) * radius
                path.addEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
            }
            return path
        }
    }

    var body: some View {
        ZStack {
            Specks(count: 44, size: 0.005, seed: 0.4).fill(.white.opacity(0.38))
            Specks(count: 25, size: 0.007, seed: 2.1).fill(.white.opacity(0.65))
                .rotationEffect(.degrees(turning ? 360 : 0))
                .animation(.linear(duration: 38).repeatForever(autoreverses: false), value: turning)
            Specks(count: 15, size: 0.0095, seed: 1.65).fill(.white.opacity(0.94))
                .rotationEffect(.degrees(turning ? 360 : 0))
                .animation(.linear(duration: 21).repeatForever(autoreverses: false), value: turning)
        }
        .onAppear { turning = moving }
    }
}

/// Share a single moving texture across a whole plot, including its separate bars.
struct ParticleField: View {
    enum Flow { case orbit, horizontal, upward }
    let flow: Flow
    let animate: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var activity
    @Environment(\.isEnabled) private var enabled
    @State private var visible = false

    var body: some View {
        let moving = animate && visible && enabled && !reduceMotion && activity != .inactive
        Group {
            if flow == .orbit {
                RingDust(moving: moving)
            } else {
                DriftingDust(horizontal: flow == .horizontal, moving: moving)
            }
        }
        .id(moving)
        .allowsHitTesting(false).accessibilityHidden(true)
        .onGeometryChange(for: Bool.self) { geometry in
            guard let viewport = geometry.bounds(of: .scrollView) else { return true }
            return viewport.intersects(CGRect(origin: .zero, size: geometry.size))
        } action: { visible = $0 }
    }
}

private struct DriftingDust: View {
    let horizontal: Bool
    let moving: Bool
    @State private var started = false

    /// Deterministic positions avoid flicker when a stat or its tooltip changes.
    private struct Specks: Shape {
        let bright: Bool

        func path(in rect: CGRect) -> Path {
            var path = Path()
            let count = Int(rect.width * rect.height / (bright ? 265 : 135))
            for i in 0..<count {
                let t = Double(i) + (bright ? 0.89 : 0.16)
                let x = (t * 0.754877666).truncatingRemainder(dividingBy: 1) * rect.width
                let y = (0.5 + 0.43 * sin(23.77 * t + sin(7.11 * t) * 9.82)) * rect.height
                let r = (bright ? 1.18 : 0.83) + 0.31 * sin(t * 17)
                path.addEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
            }
            return path
        }
    }

    var body: some View {
        GeometryReader { geo in
            let dx: CGFloat = horizontal ? geo.size.width : 0
            let dy: CGFloat = horizontal ? 0 : -geo.size.height
            ZStack {
                layer(dx: dx, dy: dy, bright: false)
                layer(dx: dx, dy: dy, bright: true)
            }
        }
        .clipped()
        .onAppear { started = moving }
    }

    private func layer(dx: CGFloat, dy: CGFloat, bright: Bool) -> some View {
        let stars = Specks(bright: bright).fill(.white.opacity(bright ? 0.88 : 0.44))
        let speed = bright ? 11.0 : 6.0
        return ZStack {
            stars
            if moving { stars.offset(x: -dx, y: -dy) }
        }
        .offset(x: started ? dx : 0, y: started ? dy : 0)
        .animation(.linear(duration: max(1, (abs(dx) + abs(dy)) / speed)).repeatForever(autoreverses: false),
                   value: started)
    }
}

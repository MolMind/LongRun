import SwiftUI

private struct Quota {
    let value: Int?
    var fraction: Double { Double(value ?? 0) / 100 }
    var label: String { value.map { "\($0)%" } ?? "—" }
    var colors: [Color] {
        guard let value else { return [.quiet, .quiet] }
        switch value {
        case ...20: return [Color(rgb: 0xC12643), Color(rgb: 0xF45B4B)]
        case ...40: return [Color(rgb: 0xA65C11), Color(rgb: 0xF09B40)]
        default: return [Color(rgb: 0x006BC7), Color(rgb: 0x5064DE), Color(rgb: 0x9165EA)]
        }
    }
}

struct QuotaRing: View {
    let value: Int?
    var large = false
    var live = false
    private var quota: Quota { Quota(value: value) }
    var body: some View {
        let width: CGFloat = large ? 9 : 6
        let side: CGFloat = large ? 92 : 54
        let arc = Circle().trim(from: 0, to: quota.fraction)
        ZStack {
            Circle().fill(Color.tile)
            Circle().strokeBorder(Color.quiet.opacity(0.18), lineWidth: width)
            if quota.fraction > 0 {
                arc.stroke(
                    AngularGradient(
                        colors: quota.colors, center: .center,
                        startAngle: .zero, endAngle: .degrees(360 * quota.fraction)),
                    style: .init(lineWidth: width, lineCap: .round)
                )
                .padding(width / 2)
                .overlay {
                    Dust(orbit: true, live: live)
                        .mask { arc.stroke(style: .init(lineWidth: width, lineCap: .round)).padding(width / 2) }
                }
                .rotationEffect(.degrees(128))
                .shadow(color: quota.colors[0].opacity(0.20), radius: 4, y: 1)
            }
            Text(quota.label).font(.system(size: large ? 16 : 11.5, weight: .semibold, design: .rounded))
                .monospacedDigit().foregroundStyle(Color.ink)
        }.frame(width: side, height: side)
            .accessibilityElement(children: .ignore).accessibilityLabel("剩余额度 \(quota.label)")
    }
}

struct QuotaBar: View {
    let value: Int?
    var live = false
    private var quota: Quota { Quota(value: value) }

    var body: some View {
        HStack(spacing: 9) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.quiet.opacity(0.16))
                    if quota.fraction > 0 {
                        Capsule().fill(LinearGradient(colors: quota.colors, startPoint: .leading, endPoint: .trailing))
                            .overlay { Dust(orbit: false, live: live).clipShape(Capsule()) }
                            .frame(width: geo.size.width * quota.fraction)
                    }
                }
            }.frame(height: 9)
            Text(quota.label).font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(value == nil ? Color.quiet : Color.muted).frame(minWidth: 37, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("剩余额度 \(quota.label)")
    }
}

/// Fixed seeds, clipped to the reported quota. No timers for background or off-screen cards.
private struct Dust: View {
    let orbit: Bool
    let live: Bool
    @State private var visible = false
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.scenePhase) private var phase
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let moves = live && visible && !reduce && phase == .active && enabled
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !moves)) { timeline in
            let time = moves ? timeline.date.timeIntervalSinceReferenceDate : 0
            Canvas { context, size in
                let count = orbit ? 35 : max(6, Int(size.width / 7))
                for index in 0..<count {
                    let t = Double(index)
                    let bright = index.isMultiple(of: 3)
                    let x: Double
                    let y: Double
                    if orbit {
                        let angle = t * 2.399963 + time * (bright ? 0.38 : 0.25)
                        let radius = size.width * (0.446 + 0.033 * sin(t * 37.17))
                        x = size.width / 2 + cos(angle) * radius
                        y = size.height / 2 + sin(angle) * radius
                    } else {
                        x = (time * (bright ? 12 : 7) + t * 0.754878 * size.width)
                            .truncatingRemainder(dividingBy: max(size.width, 1))
                        y = size.height * (0.5 + 0.36 * sin(t * 23.77))
                    }
                    let radius = (bright ? 1.05 : 0.65) + 0.2 * cos(t * 8.2)
                    let rect = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                    context.fill(Path(ellipseIn: rect), with: .color(.white.opacity(bright ? 0.86 : 0.46)))
                }
            }
        }
        .accessibilityHidden(true).allowsHitTesting(false)
        .onGeometryChange(for: Bool.self) { geo in
            guard let viewport = geo.bounds(of: .scrollView) else { return true }
            return viewport.intersects(CGRect(origin: .zero, size: geo.size))
        } action: {
            visible = $0
        }
    }
}

import SwiftUI
import LongRunCore

/// The arc encodes quota, while the symbol stays tied to the actual guard state.
struct RingStyle {
    let fraction: Double?
    let colors: [Color]
    let symbol: String

    init(_ status: GuardStatus, remaining: Double?, dark: Bool) {
        switch status {
        case .running: symbol = "waveform"
        case .restored: symbol = "play.fill"
        case .waiting: symbol = "hourglass"
        case .resting: symbol = "clock"
        case .yielding: symbol = "pause.fill"
        case .answer: symbol = "bubble.left.fill"
        case .approval, .uncertain, .missingProof, .changed, .unknown: symbol = "exclamationmark"
        case .completed: symbol = "checkmark"
        case .cancelled, .ended: symbol = "stop.fill"
        case .disconnected: symbol = "bolt.slash.fill"
        case .retrying: symbol = "arrow.clockwise"
        case .observing, .reviewing, .verifying, .activeUnverified: symbol = "eye.fill"
        }
        fraction = remaining.map { min(1, max(0, $0 / 100)) }
        guard let fraction else {
            colors = [Color(nsColor: .rgb(0x637083))]
            return
        }
        let healthy = status == .running
            ? [0x1044DE, 0x575AF7, 0xA16CFF, 0x8E48FA]
            : dark ? [0x9267D9, 0xAC8BE3, 0x8052BC, 0x6844AA] : [0x6849A0, 0x805CB3, 0x563887, 0x382060]
        let watch = [0x6431BA, 0x8653D4, 0xBA64DA, 0xC052BD]
        let low = [0xD14236, 0xF36340, 0xFF8F41, 0xFFA755]
        let empty = [0xBC163B, 0xE1264A, 0xF4434E, 0xFF6264]
        // Keep healthy pools close to the blue/violet reference. Shift to warm
        // colors around the same 20% threshold used for account selection.
        let (from, to, mix): ([Int], [Int], Double)
        switch fraction {
        case 0...0.20: (from, to, mix) = (empty, low, fraction / 0.20)
        case ...0.40: (from, to, mix) = (low, watch, (fraction - 0.20) / 0.20)
        default: (from, to, mix) = (watch, healthy, min(1, (fraction - 0.40) / 0.25))
        }
        colors = zip(from, to).map { a, b in
            let base = NSColor.rgb(a)
            return Color(nsColor: base.blended(withFraction: mix, of: .rgb(b)) ?? base)
        }
    }
}

struct GuardRing: View {
    let model: PanelModel
    let status: GuardStatus
    let remaining: Double?
    let granted: Date?
    @Environment(\.shortWindow) private var compact
    @Environment(\.colorScheme) private var appearance
    @Environment(\.longRunContrast) private var highContrast
    @State private var visible = false

    static func clock(_ seconds: Int) -> String {
        let value = max(0, seconds)
        return String(format: "%02ld:%02ld:%02ld", value / 3600, value / 60 % 60, value % 60)
    }

    var body: some View {
        let dark = appearance == .dark
        let style = RingStyle(status, remaining: remaining, dark: dark)
        let side: CGFloat = compact ? 126 : 148
        let badge: CGFloat = compact ? 24 : 28
        let phase = (granted?.timeIntervalSinceReferenceDate ?? 0).truncatingRemainder(dividingBy: 360)
        let live = visible && !model.snapshot && status == .running
        let stroke = StrokeStyle(lineWidth: side * 0.125, lineCap: .round)
        let span = 284.0 / 360
        let track = Circle().trim(from: 0, to: span)
        let tint = style.colors[0]
        let strength = (dark ? 0.24 : 0.105) + (highContrast ? 0.09 : 0) + (style.fraction == 0 ? 0.12 : 0)
        let background = style.fraction == nil ? Color.track : (dark ? style.colors[1] : tint).opacity(strength)
        ZStack {
            ZStack {
                track.stroke(background, style: stroke)
                    .padding(stroke.lineWidth / 2)
                if let fraction = style.fraction, fraction > 0 {
                    let end = span * fraction
                    let arc = Circle().trim(from: 0, to: end)
                    arc.stroke(AngularGradient(colors: style.colors, center: .center,
                                               startAngle: .zero, endAngle: .degrees(360 * end)), style: stroke)
                        .padding(stroke.lineWidth / 2)
                        .shadow(color: tint.opacity(0.17), radius: 6, y: 2)
                    ParticleField(flow: .orbit, animate: live)
                        .rotationEffect(.degrees(phase))
                        .mask { arc.stroke(style: stroke).padding(stroke.lineWidth / 2) }
                }
            }
            .rotationEffect(.degrees(128)).accessibilityHidden(true)
            GuardElapsedTime(model: model, granted: granted, size: compact ? 17 : 20, status: status)
                .tracking(-0.35).minimumScaleFactor(0.55).frame(width: side * 0.62)
            Image(systemName: style.symbol)
                .font(.system(size: badge * 0.47, weight: .bold)).foregroundStyle(.white)
                .frame(width: badge, height: badge).background(tint, in: Circle())
                .offset(y: side * 0.36).accessibilityHidden(true)
        }.frame(width: side, height: side)
            .contentShape(Circle())
            .onGeometryChange(for: Bool.self) { geometry in
                guard let viewport = geometry.bounds(of: .scrollView) else { return true }
                return viewport.intersects(CGRect(origin: .zero, size: geometry.size))
            } action: { visible = $0 }
    }
}

struct GuardElapsedTime: View {
    @ObservedObject var model: PanelModel
    let granted: Date?
    let size: CGFloat
    var status: GuardStatus? = nil
    @State private var frozenAt: Date?

    static func seconds(since granted: Date?, at now: Date) -> Int {
        granted.map { max(0, Int(now.timeIntervalSince($0))) } ?? 0
    }

    var body: some View {
        Group {
            if model.snapshot || status == .disconnected {
                digits(at: frozenAt ?? model.now)
            } else {
                TimelineView(.periodic(from: model.demo ? model.demoClockStart : granted ?? model.now, by: 1)) { context in
                    let date = model.demo ? model.now + max(0, context.date.timeIntervalSince(model.demoClockStart)) : context.date
                    digits(at: date)
                }
            }
        }
        .onAppear {
            if status == .disconnected { frozenAt = model.now }
        }
        .onChange(of: status) { _, value in
            frozenAt = value == .disconnected ? model.now : nil
        }
    }

    private func digits(at date: Date) -> some View {
        let value = GuardRing.clock(Self.seconds(since: granted, at: date))
        return Text(verbatim: value).font(.figure(size, .semibold)).lineLimit(1).foregroundStyle(Color.ink)
            .accessibilityLabel("守护时长 " + value)
    }
}

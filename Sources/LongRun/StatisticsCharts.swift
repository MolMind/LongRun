import SwiftUI

/// Dashboard marks use one blue-violet palette. The warm quota warnings
/// stay on the guard cards, where shorter arcs actually signal scarcity.
enum ChartInk {
    static let blue = Color.adaptive(0x2049DE, 0x5278FF)
    static let indigo = Color.adaptive(0x5859EE, 0x7D7AF8)
    static let violet = Color.adaptive(0x9251F4, 0xA675FF)
    static let lilac = Color.adaptive(0xB392FA, 0xC3A8FF)
    static let deep = Color.adaptive(0x482A80, 0x7450BC)
    static let bright = [blue, indigo, violet]
    static let muted = [deep, Color.adaptive(0x8055BD, 0x9877DE), lilac]

    static let events = [
        [blue, indigo],
        [violet, Color.adaptive(0xAC6BFF, 0xC38CFE)],
        [Color.adaptive(0x8EACFF, 0x88BBFF), Color.adaptive(0x7691F6, 0x6E9DFA)],
        [deep, Color.adaptive(0x674395, 0x8965B2)],
    ]
}

extension View {
    /// Composite over the plotted marks before adding labels and empty tracks.
    func chartParticles(_ flow: ParticleField.Flow, animate: Bool) -> some View {
        overlay {
            ParticleField(flow: flow, animate: animate).blendMode(.sourceAtop)
        }.compositingGroup()
    }
}

/// Each segment corresponds to a single UTC day. Its length is relative
/// to the busiest day in the selected period.
struct DailyStrip: View {
    let values: [Int]
    let labels: [String]
    let colors: [Color]
    let animate: Bool

    var body: some View {
        let peak = values.max() ?? 0
        let gap: CGFloat = values.count > 7 ? 3 : 5
        ZStack {
            HStack(spacing: gap) {
                ForEach(values.indices, id: \.self) { _ in
                    Capsule().fill(Color.track.opacity(0.65))
                }
            }
            if peak > 0 {
                LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
                    .overlay { ParticleField(flow: .horizontal, animate: animate) }
                    .mask {
                        HStack(spacing: gap) {
                            ForEach(values.indices, id: \.self) { index in
                                GeometryReader { proxy in
                                    let ratio = CGFloat(values[index]) / CGFloat(peak)
                                    Capsule().frame(width: proxy.size.width * ratio)
                                }
                            }
                        }
                    }
            }
            HStack(spacing: gap) {
                ForEach(values.indices, id: \.self) { index in
                    Color.clear.contentShape(Rectangle()).longTip(labels[index])
                        .accessibilityElement(children: .ignore).accessibilityLabel(labels[index])
                }
            }
        }.frame(height: 19)
    }
}

struct EventRing: View {
    let counts: [Int]
    let compact: Bool
    let animate: Bool

    var body: some View {
        let sum = counts.reduce(0, +)
        let side: CGFloat = compact ? 88 : 122
        let width = side * 0.14
        let multiple = counts.filter { $0 > 0 }.count > 1
        ZStack {
            if sum == 0 {
                Circle().strokeBorder(Color.track, lineWidth: width)
            } else {
                ZStack {
                    ForEach(counts.indices, id: \.self) { i in
                        if counts[i] > 0 {
                            let start = Double(counts.prefix(i).reduce(0, +)) / Double(sum)
                            let proportion = Double(counts[i]) / Double(sum)
                            let inset = multiple ? min(0.005, proportion * 0.12) : 0
                            let finish = start + proportion
                            Circle().trim(from: start + inset, to: finish - inset)
                                .stroke(AngularGradient(colors: ChartInk.events[i], center: .center,
                                                        startAngle: .degrees(360 * start),
                                                        endAngle: .degrees(360 * finish)), lineWidth: width)
                                .padding(width / 2)
                        }
                    }
                }.rotationEffect(.degrees(-90))
                    .chartParticles(.orbit, animate: animate)
            }
            Text(sum.formatted()).font(.figure(compact ? 20 : 25, .semibold))
                .lineLimit(1).minimumScaleFactor(0.6).frame(width: side * 0.61)
        }.frame(width: side, height: side)
            .accessibilityElement(children: .ignore).accessibilityLabel("共 \(sum) 个事件")
    }
}

struct ParticleBar: View {
    let animate: Bool

    var body: some View {
        ZStack(alignment: .bottom) {
            Capsule().fill(LinearGradient(colors: ChartInk.muted, startPoint: .top, endPoint: .bottom))
            ParticleField(flow: .upward, animate: animate)
                .mask(Capsule())
        }.clipped()
    }
}

import SwiftUI

extension Color {
    init(rgb value: Int) {
        self.init(
            red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255,
            blue: Double(value & 255) / 255)
    }

    static func pair(_ day: Int, _ night: Int) -> Color {
        Color(
            uiColor: UIColor { trait in
                let value = trait.userInterfaceStyle == .dark ? night : day
                return UIColor(
                    red: CGFloat(value >> 16 & 255) / 255, green: CGFloat(value >> 8 & 255) / 255,
                    blue: CGFloat(value & 255) / 255, alpha: 1)
            })
    }

    static let paper = pair(0xFCFCFD, 0x141416)
    static let tile = pair(0xFFFFFF, 0x252528)
    static let wash = pair(0xF2F2F4, 0x323236)
    static let ink = pair(0x202328, 0xF5F5F6)
    static let muted = pair(0x60646C, 0xB8B9C1)
    static let quiet = pair(0x868B94, 0x9195A1)
    static let brand = pair(0x171717, 0xF3F3F3)
    static let actionBlue = pair(0x006BC7, 0x70B6FF)
    static let positive = pair(0x21815E, 0x5DD4A4)
    static let caution = pair(0x90530C, 0xFFBC6B)
    static let danger = pair(0xBE3437, 0xFF837F)
    static let line = ink.opacity(0.11)
}

extension SessionState {
    var color: Color {
        switch self {
        case .waitingForDecision, .quotaPaused: .caution
        case .waitingForApproval, .failed: .danger
        case .completed: .positive
        case .running: .actionBlue
        default: .muted
        }
    }
}

struct PaperBackground: View {
    var body: some View {
        ZStack {
            Color.paper
            Canvas { context, size in
                var dots = Path()
                for x in stride(from: 7.0, to: size.width, by: 14) {
                    for y in stride(from: 7.0, to: size.height, by: 14) {
                        dots.addEllipse(in: CGRect(x: x, y: y, width: 1.5, height: 1.5))
                    }
                }
                context.fill(dots, with: .color(Color(rgb: 0x7154BF).opacity(0.115)))
            }.mask(LinearGradient(colors: [.black, .clear, .clear, .black], startPoint: .top, endPoint: .bottom))
            RadialGradient(
                colors: [Color(rgb: 0xA886EB).opacity(0.13), .clear],
                center: UnitPoint(x: 1.05, y: 0.22), startRadius: 0, endRadius: 184)
        }.ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct BackgroundCover: View {
    @Environment(\.scenePhase) private var phase
    var body: some View {
        if phase != .active {
            Color.paper.ignoresSafeArea().overlay { Brand() }
        }
    }
}

struct Brand: View {
    var body: some View {
        HStack(spacing: 6) {
            Image("LongRunMark").resizable().scaledToFit().frame(width: 31, height: 31).accessibilityHidden(true)
            Text("LongRun").font(.system(size: 19, weight: .semibold).italic()).tracking(-0.92).fixedSize()
        }.foregroundStyle(Color.ink)
    }
}

struct GlassCard: ViewModifier {
    var tint: Color?
    var radius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let stroke = tint?.opacity(0.22) ?? (scheme == .light ? Color.white.opacity(0.93) : .white.opacity(0.12))
        content.background {
            ZStack {
                shape.fill(Color.tile.opacity(0.78))
                    .shadow(color: Color(rgb: 0x292444).opacity(0.11), radius: 11, y: 6)
                if opaque {
                    shape.fill(Color.tile)
                } else {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(
                        LinearGradient(
                            colors: [Color.tile.opacity(0.98), Color.tile.opacity(0.68)],
                            startPoint: .topLeading, endPoint: .bottomTrailing))
                }
                if let tint {
                    shape.fill(
                        LinearGradient(
                            colors: [.clear, tint.opacity(0.045)],
                            startPoint: .top, endPoint: .bottom))
                }
            }
        }
        .overlay { shape.strokeBorder(contrast == .increased ? .muted : stroke, lineWidth: 1).allowsHitTesting(false) }
        .contentShape(shape)
    }
}

private struct CardText: ViewModifier {
    @Environment(\.dynamicTypeSize) private var size
    var lines: Int

    func body(content: Content) -> some View {
        content.lineLimit(size.isAccessibilitySize ? nil : lines)
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    func cardText(lines: Int = 2) -> some View {
        modifier(CardText(lines: lines))
    }

    func glassCard(tint: Color? = nil, radius: CGFloat = 19) -> some View {
        modifier(GlassCard(tint: tint, radius: radius))
    }

    func screenScroll(bottomInset: CGFloat = 98) -> some View {
        VStack(spacing: 0) {
            Header(now: .now)
            ScrollView {
                self.frame(maxWidth: 610, alignment: .topLeading)
                    .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, bottomInset)
                    .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
        }
        .background(PaperBackground())
        .toolbar(.hidden, for: .navigationBar)
    }
}

struct Press: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.74 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct ActionButton: ButtonStyle {
    var secondary = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
            .foregroundStyle(secondary ? Color.ink : Color.paper)
            .frame(maxWidth: .infinity, minHeight: 46)
            .padding(.horizontal, 6)
            .background(
                secondary ? Color.wash : Color.brand,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .opacity(enabled ? (configuration.isPressed ? 0.74 : 1) : 0.4)
            .contentShape(Rectangle())
    }
}

struct StatusDot: View {
    let color: Color
    var size: CGFloat = 7
    var halo = false
    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
            .background { if halo { Circle().fill(color.opacity(0.11)).padding(-4) } }
            .accessibilityHidden(true)
    }
}

struct CodexTile: View {
    var body: some View {
        Image("Codex").renderingMode(.template).resizable().scaledToFit().foregroundStyle(Color.ink).frame(
            width: 26, height: 26
        )
        .frame(width: 42, height: 42).background(Color.wash, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityHidden(true)
    }
}

struct Chevron: View {
    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.quiet)
            .accessibilityHidden(true)
    }
}

struct EmptyNote: View {
    let icon: String
    let title: String
    var body: some View {
        VStack(spacing: 15) {
            Image(systemName: icon).font(.system(size: 25, weight: .medium))
                .frame(width: 62, height: 62).glassCard(radius: 22).accessibilityHidden(true)
            Text(title).font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
        }.foregroundStyle(Color.muted).frame(maxWidth: .infinity).padding(.vertical, 70)
    }
}

struct BackLine: View {
    let name: String
    var suffix: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 9) {
            Button {
                dismiss()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").imageScale(.small)
                    Text(name)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityIdentifier("back")
            .font(.footnote.weight(.semibold))
            if let suffix {
                Text("/").foregroundStyle(Color.quiet)
                Text(suffix).foregroundStyle(Color.muted)
            }
            Spacer(minLength: 0)
        }.cardText(lines: 1).font(.footnote)
    }
}

struct DeviceStatus: View {
    let device: DeviceState
    let now: Date
    var body: some View {
        if !device.ready(at: now) {
            HStack(spacing: 8) {
                Image(systemName: "icloud.slash")
                Text(device.link == .ready ? "等待同步" : device.link.title)
                if let date = device.snapshot?.lastSyncedAt {
                    Text("·")
                    Text("上次同步 \(date.formatted(.dateTime.month().day().hour().minute()))")
                }
                Spacer(minLength: 0)
            }
            .font(.caption.weight(.medium)).foregroundStyle(Color.muted)
            .padding(.horizontal, 4).padding(.vertical, 6)
        }
    }
}

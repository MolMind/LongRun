import AppKit
import SwiftUI
import LongRunCore

extension EnvironmentValues {
    @Entry var longRunContrast = false
    @Entry var shortWindow = false
}

extension NSColor {
    static func rgb(_ color: Int) -> NSColor {
        .init(
            srgbRed: CGFloat((color >> 16) & 255) / 255, green: CGFloat((color >> 8) & 255) / 255,
            blue: CGFloat(color & 255) / 255, alpha: 1)
    }
}

extension Color {
    static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                NSColor.rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
            })
    }
    static let paper = adaptive(0xFFFFFF, 0x181818)
    static let sidebar = adaptive(0xF6F6F6, 0x212121)
    static let surface = adaptive(0xFFFFFF, 0x2C2C2C)
    static let ink = adaptive(0x202020, 0xEDEDED)
    static let inverse = adaptive(0xFFFFFF, 0x181818)
    static let muted = adaptive(0x565656, 0xBDBDBD)
    static let caption = adaptive(0x696969, 0xAAAAAA)
    static let subtle = adaptive(0xF4F4F4, 0x373737)
    static let track = adaptive(0xE6E6E6, 0x444444)
    static let live = adaptive(0x006BC7, 0x72B7FF)
    static let wash = adaptive(0xE4F1FF, 0x203B55)
    static let danger = adaptive(0xC23434, 0xFF8585)
    static let brand = adaptive(0x171717, 0xF5F5F5)
    static let waiting = adaptive(0x87510A, 0xF1BA73)
    static let line = ink.opacity(0.12)
    static let sheen = Color.black.opacity(0.07)
}

extension Font {
    // Yuanti is an optional macOS font. Never trigger a download to show a title.
    private static let hasYuanti = NSFont(name: "STYuanti-SC-Bold", size: 16) != nil
    static func heading(_ size: CGFloat) -> Font {
        hasYuanti
            ? .custom("STYuanti-SC-Bold", fixedSize: size) : .system(size: size, weight: .semibold, design: .rounded)
    }
    static func label(_ size: CGFloat) -> Font {
        hasYuanti
            ? .custom("STYuanti-SC-Regular", fixedSize: size) : .system(size: size, weight: .medium, design: .rounded)
    }
    static func display(_ size: CGFloat) -> Font { .custom("AvenirNext-DemiBold", fixedSize: size) }
    static func figure(_ size: CGFloat, _ weight: Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .rounded).monospacedDigit()
    }
}

@MainActor enum Tabler {
    private static var cache: [String: NSImage] = [:]
    static func image(_ name: String, size: CGFloat, weight: CGFloat = 1.85) -> NSImage {
        let key = "\(name)-\(size)-\(weight)"
        if let cached = cache[key] { return cached }
        let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" width="\(size)" height="\(size)" viewBox="0 0 24 24" fill="none" stroke="black" stroke-width="\(weight)" stroke-linecap="round" stroke-linejoin="round">
            \(Symbols.paths[name] ?? "")
            </svg>
            """
        let icon = NSImage(data: Data(svg.utf8)) ?? NSImage(size: NSSize(width: size, height: size))
        icon.isTemplate = true
        cache[key] = icon
        return icon
    }
}

struct Icon: View {
    let name: String
    let size: CGFloat
    let weight: CGFloat
    init(_ name: String, _ size: CGFloat = 17, weight: CGFloat = 1.85) {
        self.name = name
        self.size = size
        self.weight = weight
    }
    var body: some View {
        Image(nsImage: Tabler.image(name, size: size, weight: weight))
            .renderingMode(.template).resizable().frame(width: size, height: size).accessibilityHidden(true)
    }
}

struct TileIcon: View {
    let name: String
    var highlight: Bool = false
    var size: CGFloat = 30
    var body: some View {
        Icon(name, size * 0.63).foregroundStyle(highlight ? Color.brand : .ink)
            .frame(width: size, height: size).background(
                highlight ? Color.brand.opacity(0.12) : .ink.opacity(0.10),
                in: RoundedRectangle(cornerRadius: size * 0.32, style: .continuous))
    }
}

struct Surface: ViewModifier {
    @Environment(\.longRunContrast) private var contrast
    var fill: Color = .surface
    var radius: CGFloat = 16
    func body(content: Content) -> some View {
        let outline = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content.background(fill, in: outline)
            .overlay(outline.strokeBorder(contrast ? Color.ink.opacity(0.6) : .line).allowsHitTesting(false))
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(spacing: 0) { content() }
            .padding(.horizontal, 15).frame(maxWidth: .infinity)
            .modifier(Surface())
    }
}

enum Treatment { case plain, tinted, primary, warning, danger }

struct Pill: View {
    let title: String
    let icon: String?
    var style: Treatment
    var large: Bool
    var action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) var enabled
    @Environment(\.longRunContrast) var contrast

    init(
        _ title: String, _ icon: String? = nil, _ style: Treatment = .plain,
        large: Bool = false, action: @escaping () -> Void
    ) {
        self.title = title; self.icon = icon; self.style = style; self.large = large; self.action = action
    }
    private var ink: Color {
        switch style {
        case .plain: .ink
        case .tinted: .brand
        case .primary: .inverse
        case .warning: .danger
        case .danger: .danger
        }
    }
    private var fill: AnyShapeStyle {
        switch style {
        case .plain: AnyShapeStyle(Color.sidebar)
        case .tinted: AnyShapeStyle(Color.wash)
        case .warning: AnyShapeStyle(Color.danger.opacity(0.09))
        case .danger: AnyShapeStyle(Color.sidebar)
        case .primary: AnyShapeStyle(Color.brand)
        }
    }
    var body: some View {
        let shape = Capsule()
        Button(action: action) {
            HStack(spacing: large ? 7 : 5) {
                if let icon { Icon(icon, large ? 18 : 16, weight: 2) }
                Text(title).lineLimit(1).fixedSize().font(.system(size: large ? 15 : 13, weight: .medium))
            }
            .foregroundStyle(ink)
            .padding(.horizontal, 13).frame(maxWidth: large ? .infinity : nil).frame(height: large ? 39 : 35)
            .background {
                shape.fill(fill).shadow(
                    color: .sheen, radius: 3, y: 2)
            }
            .overlay {
                shape.fill((style == .primary ? Color.inverse : .brand).opacity(hover ? 0.08 : 0))
                shape.strokeBorder(contrast ? Color.ink.opacity(0.65) : .line)
            }
            .contentShape(shape)
        }.buttonStyle(.plain).opacity(enabled ? 1 : 0.45).onHover { hover = $0 }
    }
}

struct RoundButton: View {
    let icon: String
    let label: String
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Icon(icon, 16, weight: 2).foregroundStyle(Color.brand).frame(width: 28, height: 28)
                .background(Color.surface, in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain).accessibilityLabel(label).longTip(label)
    }
}

struct NavigationRow: View {
    let icon: String
    let title: String
    var subtitle: String?
    var highlight = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                TileIcon(name: icon, highlight: highlight)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.heading(15)).lineLimit(1)
                    if let subtitle { Text(subtitle).font(.system(size: 12)).foregroundStyle(Color.muted).lineLimit(1) }
                }
                Spacer(minLength: 4)
                Icon("chevron-right", 15).foregroundStyle(Color.muted)
            }.frame(height: subtitle == nil ? 52 : 62).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct BrandMark: View {
    var size: CGFloat
    var body: some View {
        Image(nsImage: LongRunMark.template).renderingMode(.template).resizable()
            .frame(width: size, height: size)
            .foregroundStyle(Color.ink)
            .accessibilityHidden(true)
    }
}

struct Brand: View {
    var size: CGFloat = 19

    var body: some View {
        HStack(spacing: size * 0.33) {
            BrandMark(size: size * 1.57)
            Text("LongRun").font(.system(size: size, weight: .semibold).italic())
                .tracking(-size * 0.048).fixedSize()
        }
    }
}

import AppKit

enum SkinTheme: String, CaseIterable, Codable {
    case dragon = "Dragon"
    case whale = "Whale"
    case eclipse = "Eclipse"
    case eyes = "Eyes"
    case limitless = "Limitless"
    case crows = "Crows"
    case meadow = "Meadow"
    case daisy = "Daisy"
    case iMiss = "IMiss"
    case video = "Video"

    var extraArt: [String] {
        switch self {
        case .dragon, .daisy, .iMiss, .video: []
        case .meadow: ["Sunlit"]
        case .whale: ["Punch"]
        case .eyes: ["Gaze"]
        case .eclipse: ["Midnight"]
        case .limitless: ["Violet", "Ink"]
        case .crows: ["Seal"]
        }
    }

    var name: String {
        switch self {
        case .dragon: "星芒觉醒 2.0"
        case .whale: "一拳清零"
        case .eclipse: "永夜降临"
        case .eyes: "双瞳觉醒"
        case .limitless: "虚式 · 茈"
        case .crows: "鸦影月读"
        case .meadow: "暮光书页"
        case .daisy: "Bug 止步"
        case .iMiss: "初雪来信"
        case .video: "启动视频"
        }
    }
    var edition: String {
        switch self {
        case .dragon: "龙娘版"
        case .whale: "鲸娘版"
        case .eclipse: "龙娘 × 鲸娘"
        case .eyes: "佐助"
        case .limitless: "五条悟"
        case .crows: "宇智波鼬"
        case .meadow: "Claude · 写实"
        case .daisy: "Claude · 卡通"
        case .iMiss: "爱妳斯"
        case .video: "视频版"
        }
    }

    static let daylightLine = "天黑，请闭眼。"
    static let midnightLine = "嘘，找到你了。"
    static let meadowLines = (first: "把晚霞夹进书里", second: "翻开新的一页")
    static let daisyLines = (first: "代码请进！", second: "Bug 止步！")

    private static let diagnostics = [
        "  40  │ const result = await run(task)",
        "  41  │ return result.data.map(render)",
        "  ✕   TypeError   Cannot read property of null",
        "      at renderTask (src/task.ts:41:17)",
        "      at async main (src/index.ts:8:3)",
        "  FAIL   tests/session.test.ts",
        "  ✕   AssertionError   expected 0, got 1",
        "  27  │ expect(errors.length).toBe(0)",
        "      │                       ^",
        "      at session.test.ts:27:23",
        "  Tests   1 failed,  23 passed",
    ]
    var layerCount: Int {
        switch self {
        case .dragon: 3
        case .whale: 3 + Self.diagnostics.count
        default: 0  // The artwork already includes its lettering.
        }
    }

    @MainActor private func diagnostic(_ layer: CATextLayer, line: Int, rect: CGRect, time: Double) {
        layer.isHidden = time < 2.05 || rect.width / rect.height < 1.14
        if layer.isHidden { return }
        let h = rect.height, w = rect.width
        let size = min(w * 0.0123, h * 0.023)
        let index = line < 5 ? line : line - 5
        let progress = max(0, min(1, (time - 2.05 - Double(index) * 0.046) / 0.22))
        let error = [2, 5, 6, 8, 10].contains(line)
        layer.opacity = Float(progress * (error ? 0.47 : 0.29))
        layer.contentsScale = 2
        layer.shadowOpacity = 0
        if layer.fontSize != size || layer.string == nil {
            layer.fontSize = size
            let color =
                error
                ? NSColor(srgbRed: 0.90, green: 0.18, blue: 0.28, alpha: 1)
                : NSColor(srgbRed: 0.16, green: 0.28, blue: 0.49, alpha: 1)
            layer.string = NSAttributedString(
                string: Self.diagnostics[line],
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: size, weight: error ? .bold : .medium),
                    .foregroundColor: color,
                ])
        }
        let top = h * (line < 5 ? 0.041 : 0.737) + CGFloat(index) * size * 1.6
        let slide = (1 - progress) * 0.033 + (time - 2.4) * 0.004
        layer.frame = CGRect(x: w * (0.017 - slide), y: h - top - size * 1.38, width: w * 0.39, height: size * 1.38)
    }

    @MainActor func caption(_ labels: [CATextLayer], rect: CGRect, time: Double) {
        let impact = time > 1.94
        let narrow = rect.width / rect.height < 1.14
        let w = rect.width, h = rect.height
        let unit = min(w / 1100, h / 670) * (narrow ? 1.32 : 1)
        let text = [
            "Codex", impact ? "对 Bug 除外！" : "今天也要温柔一点", impact ? "02   /   BUG   SMASH" : "01   /   SOFT   START",
        ]
        for (index, label) in labels.enumerated() {
            if index >= 3 {
                diagnostic(label, line: index - 3, rect: rect, time: time)
                continue
            }
            let size = [97.0, 27, 12][index] * unit
            let offset = [0.0, 0.11, 0.0][index]
            let a = min(1, max(0, (time - (impact ? 2.04 : 0.14) - offset) / (impact ? 0.16 : 0.38)))
            let out = impact ? 1 : min(1, max(0, (1.84 - time) / 0.15))
            label.opacity = Float(a * out)
            let tint =
                index == 2
                ? NSColor(srgbRed: 0.1, green: 0.32, blue: 0.9, alpha: 1)
                : NSColor(srgbRed: 0.045, green: 0.09, blue: 0.21, alpha: 1)
            label.shadowOpacity = 0
            label.contentsScale = 2
            let font = NSFont.systemFont(ofSize: size, weight: index == 0 ? .black : .bold)
            if (label.string as? NSAttributedString)?.string != text[index] || label.fontSize != size
                || label.name != text[2]
            {
                label.name = text[2]
                label.fontSize = size
                label.string = NSAttributedString(
                    string: text[index],
                    attributes: [.font: font, .foregroundColor: tint, .kern: [-4, 1.5, 1][index] * unit])
            }
            label.setAffineTransform(.identity)
            label.frame = CGRect(
                x: w * 0.075, y: h * (narrow ? 0.128 : 0.452) + [0, -42, 135][index] * unit, width: w * 0.87,
                height: size * 1.38)
            label.isHidden = narrow && index == 2
            label.setAffineTransform(CGAffineTransform(translationX: -52 * (1 - a) * (1 - a) * unit, y: 0))
        }
    }
}

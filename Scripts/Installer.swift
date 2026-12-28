import AppKit

/// Finder draws the actual app and Applications link over this artwork.
@main @MainActor enum Installer {
    static let size = NSSize(width: 660, height: 380)
    static let ink = NSColor(srgbRed: 0.063, green: 0.063, blue: 0.071, alpha: 1)
    static let accent = NSColor(srgbRed: 1, green: 0.29, blue: 0.11, alpha: 1)

    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        guard let icon = NSImage(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        for scale in [1, 2] {
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0)!
            let context = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            context.translateBy(x: 0, y: CGFloat(bitmap.pixelsHigh))
            context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            draw(icon: icon)
            NSGraphicsContext.restoreGraphicsState()
            try bitmap.tiffRepresentation!.write(to: folder.appending(path: "background-\(scale)x.tiff"))
        }
    }

    static func draw(icon: NSImage) {
        let paper = NSColor(srgbRed: 0.953, green: 0.953, blue: 0.945, alpha: 1)
        NSGradient(starting: .white, ending: paper)!.draw(in: NSRect(origin: .zero, size: size), angle: 90)

        ink.setFill()
        NSBezierPath(roundedRect: NSRect(x: 28, y: 24, width: 604, height: 100), xRadius: 21, yRadius: 21).fill()
        let title = NSAttributedString(string: "LongRun", attributes: [
            .font: NSFont.systemFont(ofSize: 31, weight: .semibold), .foregroundColor: NSColor.white])
        title.draw(at: NSPoint(x: 53, y: 44))
        let platform = NSAttributedString(string: "macOS", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor(white: 0.74, alpha: 1)])
        platform.draw(at: NSPoint(x: 55, y: 86))
        icon.draw(in: NSRect(x: 516, y: 32, width: 84, height: 84), from: .zero, operation: .sourceOver,
                  fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])

        for center: CGFloat in [166, 494] {
            let rect = NSRect(x: center - 84, y: 151, width: 168, height: 155)
            let card = NSBezierPath(roundedRect: rect, xRadius: 22, yRadius: 22)
            NSColor(white: 1, alpha: 0.78).setFill()
            card.fill()
            NSColor(white: 0.86, alpha: 1).setStroke()
            card.stroke()
        }
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: 304, y: 222))
        arrow.line(to: NSPoint(x: 356, y: 222))
        arrow.move(to: NSPoint(x: 344, y: 210))
        arrow.line(to: NSPoint(x: 356, y: 222))
        arrow.line(to: NSPoint(x: 344, y: 234))
        arrow.lineCapStyle = .round
        arrow.lineJoinStyle = .round
        arrow.lineWidth = 3
        accent.setStroke()
        arrow.stroke()

        let instruction = NSAttributedString(string: "将 LongRun 拖到「应用程序」即可安装", attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: ink])
        instruction.draw(at: NSPoint(x: (size.width - instruction.size().width) / 2, y: 329))
    }
}

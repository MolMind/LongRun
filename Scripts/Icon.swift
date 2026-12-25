import AppKit

@main enum DrawIcon {
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let n = points * scale
                let rep = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                    bytesPerRow: 0, bitsPerPixel: 0)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                let factor = CGFloat(n) / 1024
                NSGraphicsContext.current?.cgContext.scaleBy(x: factor, y: factor)
                let square = NSRect(x: 100, y: 100, width: 824, height: 824)
                let path = NSBezierPath(roundedRect: square, xRadius: 185, yRadius: 185)
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = NSColor(srgbRed: 0.15, green: 0.21, blue: 0.35, alpha: 0.20)
                shadow.shadowBlurRadius = 25 * factor
                shadow.shadowOffset = NSSize(width: 0, height: -14 * factor)
                shadow.set()
                NSColor.white.setFill()
                path.fill()
                NSGraphicsContext.restoreGraphicsState()
                let top = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
                let bottom = NSColor(srgbRed: 0.92, green: 0.92, blue: 0.92, alpha: 1)
                NSGradient(starting: bottom, ending: top)?.draw(in: path, angle: 76)
                path.lineWidth = 3
                NSColor(srgbRed: 0.86, green: 0.86, blue: 0.86, alpha: 1).setStroke()
                path.stroke()
                let inset: CGFloat = n <= 32 ? 53 : 76
                LongRunMark.image.draw(in: square.insetBy(dx: inset, dy: inset))
                NSGraphicsContext.restoreGraphicsState()
                let name = "icon_\(points)x\(points)" + (scale == 1 ? "" : "@2x") + ".png"
                try rep.representation(using: .png, properties: [:])!.write(to: folder.appending(path: name))
            }
        }
    }
}

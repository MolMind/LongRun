// Run Tools/refresh-assets.sh from macOS. Reuse the desktop artwork at build time only.
import AppKit
import ImageIO
import UniformTypeIdentifiers

@main enum PhoneIcon {
    @MainActor static func main() throws {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 4096,
                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CocoaError(.coderInvalidValue) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let bounds = NSRect(x: 0, y: 0, width: 1024, height: 1024)
        NSGradient(starting: NSColor(white: 0.92, alpha: 1), ending: .white)?.draw(in: bounds, angle: 76)
        LongRunMark.image.draw(in: bounds.insetBy(dx: 96, dy: 96))
        NSGraphicsContext.restoreGraphicsState()

        // A 24-bit NSBitmapImageRep can have no drawing context. Check both the paper and the mark.
        guard let image = context.makeImage(), let data = context.data else { throw CocoaError(.coderInvalidValue) }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        let hasPaper = bytes[0] > 210
        let hasInk = bytes[(512 * 1024 + 512) * 4] < 70
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        guard hasPaper, hasInk,
            let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.coderInvalidValue) }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
    }
}

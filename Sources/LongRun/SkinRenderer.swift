import AppKit
import MetalKit
import QuartzCore

@MainActor final class SkinRenderer: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipe: MTLRenderPipelineState
    let art: MTLTexture
    let mask: MTLTexture
    let additionalArt: [MTLTexture]
    private let flock: (pipeline: MTLRenderPipelineState, plumage: MTLTexture)?
    var start: Double = 0
    let speed: Double
    var elapsed: Double { start == 0 ? 0 : (CACurrentMediaTime() - start) * speed }
    init?(speed: Double, theme: SkinTheme, files: [String: URL]) {
        self.speed = speed
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
            let shader = Bundle.module.url(forResource: theme.rawValue, withExtension: "msl"),
            let image = files[theme.rawValue],
            let src = try? String(contentsOf: shader, encoding: .utf8),
            let lib = try? device.makeLibrary(source: src, options: nil)
        else { return nil }
        self.device = device
        self.queue = queue
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "vertexMain")
        let fragment: String? = switch theme {
        case .dragon, .whale: "dragon"
        case .eyes: "eyes"
        case .eclipse: "eclipse"
        case .limitless: "limitless"
        case .crows: "crows"
        case .meadow: "meadow"
        case .daisy: "daisy"
        case .iMiss: "iMiss"
        case .video: nil
        }
        guard let fragment else { return nil }
        d.fragmentFunction = lib.makeFunction(name: fragment)
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipe = try? device.makeRenderPipelineState(descriptor: d),
            let art = try? MTKTextureLoader(device: device).newTexture(
                URL: image,
                options: [.SRGB: false, .textureStorageMode: NSNumber(value: MTLStorageMode.shared.rawValue)]),
            art.pixelFormat == .rgba8Unorm || art.pixelFormat == .bgra8Unorm
        else { return nil }
        self.pipe = pipe
        self.art = art
        let loader = MTKTextureLoader(device: device)
        var textures: [MTLTexture] = []
        for name in theme.extraArt {
            guard let url = files[name],
                let texture = try? loader.newTexture(URL: url, options: [.SRGB: false])
            else { return nil }
            textures.append(texture)
        }
        additionalArt = textures
        if theme == .crows {
            d.vertexFunction = lib.makeFunction(name: "flight")
            d.fragmentFunction = lib.makeFunction(name: "plumage")
            d.colorAttachments[0].isBlendingEnabled = true
            d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            d.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            guard let pipeline = try? device.makeRenderPipelineState(descriptor: d),
                let url = files["Plumage"],
                let parts = try? loader.newTexture(URL: url, options: [.SRGB: false, .generateMipmaps: true])
            else { return nil }
            flock = (pipeline, parts)
        } else {
            flock = nil
        }
        let mask = theme.layerCount == 0 ? Self.lettering(device, theme) : Self.silhouette(device, art, theme)
        guard let mask else { return nil }
        self.mask = mask
        super.init()
    }

    // The shaders sample the title and two lines of dialogue independently.
    private static func lettering(_ device: MTLDevice, _ theme: SkinTheme) -> MTLTexture? {
        let w = 1536, h = 768
        var pixels = [UInt8](repeating: 0, count: w * h)
        return pixels.withUnsafeMutableBytes { buffer in
            guard let data = buffer.baseAddress,
                let context = CGContext(data: data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return nil }
            func draw(_ string: String, font name: String, size: CGFloat, tracking: CGFloat, centerY: CGFloat) {
                let font = NSFont(name: name, size: size) ?? NSFont.systemFont(ofSize: size)
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
                    .font: font, .foregroundColor: NSColor.white, .kern: tracking,
                ]))
                let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                context.textPosition = CGPoint(x: CGFloat(w) / 2 - bounds.midX, y: CGFloat(h) - centerY - bounds.midY)
                CTLineDraw(line, context)
            }
            if theme == .iMiss {
                draw("Codex", font: "ChalkboardSE-Bold", size: 488, tracking: 6, centerY: 218)
                draw("欢迎回来，漂泊者", font: "HannotateSC-W7", size: 137, tracking: 15, centerY: 588)
                return monoTexture(device, w, h, data)
            }
            if theme == .daisy {
                draw("Codex", font: "AvenirNext-Heavy", size: 447, tracking: -9, centerY: 224)
                draw(SkinTheme.daisyLines.first, font: "PingFangSC-Semibold", size: 132, tracking: 12, centerY: 528)
                draw(SkinTheme.daisyLines.second, font: "PingFangSC-Semibold", size: 132, tracking: 12, centerY: 688)
                return monoTexture(device, w, h, data)
            }
            draw("Codex", font: "Didot", size: 512, tracking: -29, centerY: 224)
            if theme == .crows {
                draw(theme.name, font: "STKaitiSC-Bold", size: 126, tracking: 41, centerY: 528)
                draw("鼬", font: "STSongti-SC-Black", size: 116, tracking: 0, centerY: 688)
                return monoTexture(device, w, h, data)
            }
            let subtitle = switch theme {
            case .limitless: "虚 式 「 茈 」"
            case .eyes: "双 瞳 觉 醒"
            case .meadow: SkinTheme.meadowLines.first
            default: SkinTheme.daylightLine
            }
            draw(subtitle, font: "STSongti-SC-Bold", size: 98, tracking: 24, centerY: 528)
            let second = theme == .meadow ? SkinTheme.meadowLines.second : SkinTheme.midnightLine
            draw(second, font: "STSongti-SC-Bold", size: 98, tracking: 24, centerY: 688)
            return monoTexture(device, w, h, data)
        }
    }

    private static func silhouette(_ device: MTLDevice, _ art: MTLTexture, _ theme: SkinTheme) -> MTLTexture? {
        // Flood from the upper corners to separate the pale hair from the lavender background.
        let w = art.width, h = art.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        art.getBytes(&pixels, bytesPerRow: 4 * w, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        var matte = [UInt8](repeating: 255, count: w * h)
        var stack = [0, w - 1]
        let threshold: UInt8 = theme == .whale ? 240 : 210
        while let i = stack.popLast() {
            if matte[i] == 0 || pixels[4 * i + 1] < threshold { continue }
            matte[i] = 0
            if i % w > 0 { stack.append(i - 1) }
            if i % w < w - 1 { stack.append(i + 1) }
            if i >= w { stack.append(i - w) }
            if i < w * (h - 1) { stack.append(i + w) }
        }
        return monoTexture(device, w, h, matte)
    }

    private static func monoTexture(_ device: MTLDevice, _ w: Int, _ h: Int, _ pixels: UnsafeRawPointer) -> MTLTexture? {
        let md = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: false)
        md.storageMode = .shared
        guard let mask = device.makeTexture(descriptor: md) else { return nil }
        mask.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: pixels, bytesPerRow: w)
        return mask
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        guard let surface = view.currentDrawable else { return }
        if start == 0 { start = CACurrentMediaTime() }
        guard let cmd = frame(into: surface.texture, time: Float(elapsed)) else { return }
        cmd.present(surface)
        cmd.commit()
    }

    func frame(into texture: MTLTexture, time: Float) -> MTLCommandBuffer? {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let cmd = queue.makeCommandBuffer(), let e = cmd.makeRenderCommandEncoder(descriptor: pass)
        else { return nil }
        e.setRenderPipelineState(pipe)
        var u = SIMD4<Float>(Float(texture.width), Float(texture.height), time, 0)
        e.setFragmentBytes(&u, length: 16, index: 0)
        e.setFragmentTexture(art, index: 0)
        e.setFragmentTexture(mask, index: 1)
        for (index, texture) in additionalArt.enumerated() { e.setFragmentTexture(texture, index: 2 + index) }
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        if let flock {
            e.setRenderPipelineState(flock.pipeline)
            e.setVertexBytes(&u, length: MemoryLayout.size(ofValue: u), index: 0)
            e.setFragmentTexture(flock.plumage, index: 0)
            // Each bird uses 18 strips per wing, a tail and a body. Loose feathers use one quad.
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 38 * 6, instanceCount: 90 + 38)
        }
        e.endEncoding()
        return cmd
    }
}

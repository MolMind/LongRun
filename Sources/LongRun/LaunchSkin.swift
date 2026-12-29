import AVFoundation
import AppKit
import MetalKit
import SwiftUI

private final class SkinCanvas: MTKView {
    var skip: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { skip?() }
}

// Keep playback on the same panel as Metal skins so that window handoffs,
// focus changes and click-to-skip work identically for both.
final class SkinMovie: NSView {
    private let player: AVPlayer
    private let video: AVPlayerLayer
    private let speed: Float
    private var fittedSize: CGSize = .zero
    var skip: (() -> Void)?
    var elapsed: Double { player.currentTime().seconds }
    var failed: Bool { player.status == .failed || player.currentItem?.status == .failed }
    var ready: Bool { video.isReadyForDisplay }

    init(frame: NSRect, url: URL, speed: Double) {
        self.speed = Float(speed)
        let asset = AVURLAsset(url: url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player.isMuted = true
        player.allowsExternalPlayback = false
        video = AVPlayerLayer(player: player)
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(video)
        fitVideo()
    }
    required init?(coder: NSCoder) { nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { skip?() }
    func resume() { player.rate = speed }
    func pause() { player.pause() }
    func fitVideo() {
        let size = player.currentItem?.presentationSize ?? .zero
        guard video.frame != bounds || size != fittedSize else { return }
        fittedSize = size
        let scale = bounds.width * size.height / max(1, bounds.height * size.width)
        // Fill typical desktop windows. Preserve the title in narrow or ultrawide windows.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.videoGravity = (0.89...1.13).contains(scale) ? .resizeAspectFill : .resizeAspect
        video.frame = bounds
        CATransaction.commit()
    }
}

// WindowServer returns windows front to back. A launch can replace the splash
// window or raise the same window again when the web content becomes ready.
struct SkinTracking {
    enum Action: Equatable {
        case wait, pause, finish
        case display(CGWindowID, CGRect, raise: Bool)
    }
    let owner: pid_t
    let preview: CGWindowID?
    let started: Double
    private(set) var missingSince: Double?
    private(set) var target: CGWindowID?

    mutating func update(now: Double, foreground: Bool, top: CGFloat, windows: [[String: Any]], panel: CGWindowID?)
        -> Action
    {
        var abovePanel = true
        if foreground {
            for w in windows {
                guard let id = w["kCGWindowNumber"] as? CGWindowID else { continue }
                if id == panel { abovePanel = false; continue }
                guard w["kCGWindowOwnerPID"] as? pid_t == owner,
                    w["kCGWindowLayer"] as? Int == 0,
                    preview == nil || preview == id,
                    (w["kCGWindowAlpha"] as? Double ?? 1) > 0,
                    let b = w["kCGWindowBounds"] as? [String: CGFloat],
                    let x = b["X"], let y = b["Y"], let width = b["Width"], let height = b["Height"],
                    width >= 450, height > 300, width != 500 || height != 500
                else { continue }
                let rect = CGRect(x: x, y: top - y - height, width: width, height: height)
                let raise = abovePanel || target != id || missingSince != nil
                target = id
                missingSince = nil
                return .display(id, rect, raise: raise)
            }
        }
        guard target != nil else { return now - started < 12 ? .wait : .finish }
        if missingSince == nil { missingSince = now }
        return now - (missingSince ?? now) < 1.5 ? .pause : .finish
    }
}

@MainActor final class LaunchSkin: NSObject, ObservableObject {
    static let greeting = "欢迎回来，旅行者"
    private let store: UserDefaults?
    let library: SkinLibrary
    @Published private(set) var selectedID: String
    @Published private(set) var activeID: String?
    @Published var showingDetails = false
    var selection: SkinTheme { selectedItem?.template ?? .dragon }
    var selectedItem: SkinItem? { library.items.first { $0.id == selectedID } }
    var active: SkinTheme? { activeID.flatMap { library.installed[$0]?.template } }
    func open(_ theme: SkinTheme) { openID(theme.rawValue) }
    func openID(_ id: String) {
        selectedID = id
        showingDetails = true
    }
    func apply() {
        guard library.installed[selectedID] != nil else { return }
        activeID = activeID == selectedID ? nil : selectedID
        store?.set(activeID, forKey: "skin.theme")
        if activeID == nil { close() } else { library.record(.apply, item: library.installed[selectedID]) }
    }
    func uninstall() {
        do {
            try library.remove(selectedID)
            if activeID == selectedID {
                activeID = nil
                store?.removeObject(forKey: "skin.theme")
            }
            if playingID == selectedID { close() }
            if selectedItem == nil { showingDetails = false }
        } catch { library.notice = "无法移除皮肤，请稍后重试。" }
    }
    var enabled: Bool { active != nil }
    @Published private var greetings = [String: String]()
    private func greetingKey(_ id: String) -> String { id == "Dragon" ? "skin.welcome" : "skin.welcome." + id }
    private func message(_ id: String) -> String {
        greetings[id] ?? String((store?.string(forKey: greetingKey(id)) ?? "").prefix(16))
    }
    var welcome: String {
        get { message(selectedID) }
        set { greetings[selectedID] = newValue; store?.set(newValue, forKey: greetingKey(selectedID)) }
    }
    @Published private var rates: [String: Double]
    var speed: Double {
        get { rate(selectedID) }
        set {
            rates[selectedID] = newValue
            store?.set(newValue, forKey: "skin.speed." + selectedID)
        }
    }
    @Published var unavailable = false
    func subtitle(_ id: String) -> String { let text = message(id); return text.isEmpty ? Self.greeting : text }
    private var window: NSPanel?
    private var motion: SkinRenderer?
    private var labels = [CATextLayer]()
    private var tracking: Timer?
    private var session: SkinTracking?
    private var playingID = ""
    private var playing = SkinTheme.dragon
    private var duration: Double = 0
    private var movie: SkinMovie? { window?.contentView as? SkinMovie }

    init(demo: Bool) {
        let defaults: UserDefaults? = demo ? nil : .standard
        store = defaults
        let library = SkinLibrary(demo: demo)
        self.library = library
        let saved = defaults?.string(forKey: "skin.theme")
        selectedID = saved ?? "Dragon"
        activeID = saved.flatMap { library.installed[$0]?.id }
        rates = [:]
        super.init()
        if saved != nil && activeID == nil { defaults?.removeObject(forKey: "skin.theme") }
    }
    private func rate(_ id: String) -> Double {
        let value =
            rates[id] ?? (store?.object(forKey: "skin.speed." + id) as? Double) ?? store?.double(forKey: "skin.speed")
            ?? 1
        return [1.0, 1.25, 1.5].contains(value) ? value : 1
    }
    func observeLaunches() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(launched(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
    }
    @objc private func launched(_ note: Notification) {
        guard let activeID, let active, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == "com.openai.codex"
        else { return }
        playingID = activeID
        playing = active
        start(app.processIdentifier)
    }
    func preview() {
        guard let host = NSApp.windows.first(where: { $0 is ClientWindow && $0.isVisible }) else { return }
        guard library.installed[selectedID] != nil else { return }
        playingID = selectedID
        playing = selection
        start(ProcessInfo.processInfo.processIdentifier, id: CGWindowID(host.windowNumber))
    }
    private func start(_ pid: pid_t, id: CGWindowID? = nil) {
        close()
        session = SkinTracking(owner: pid, preview: id, started: CACurrentMediaTime())
        let timer = Timer(
            timeInterval: 1.0 / 60, target: self, selector: #selector(syncWindow), userInfo: nil, repeats: true)
        tracking = timer
        RunLoop.main.add(timer, forMode: .common)
        syncWindow()
    }
    @objc private func syncWindow() {
        guard let owner = session?.owner else { return }
        let now = CACurrentMediaTime()
        guard now - (session?.started ?? now) < 24 else { close(); return }
        let top = NSScreen.screens.first?.frame.maxY
        let foreground = top != nil && NSWorkspace.shared.frontmostApplication?.processIdentifier == owner
        let windows =
            foreground
            ? CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] : nil
        let pauseStart = session?.missingSince
        let panelID = window.flatMap { CGWindowID(exactly: $0.windowNumber) }
        guard
            let action = session?.update(
                now: now, foreground: foreground, top: top ?? 0, windows: windows ?? [], panel: panelID)
        else { return }
        let rect: CGRect
        switch action {
        case .wait: return
        case .finish: close(); return
        case .pause:
            if pauseStart == nil {
                (window?.contentView as? SkinCanvas)?.isPaused = true
                movie?.pause()
                window?.orderOut(nil)
            }
            return
        case .display(let id, let bounds, let raise):
            rect = bounds
            if window == nil {
                show(rect, id)
            } else {
                if let pauseStart, let motion, motion.start > 0 { motion.start += now - pauseStart }
                if raise { window?.order(.above, relativeTo: Int(id)) }
                if pauseStart != nil {
                    (window?.contentView as? SkinCanvas)?.isPaused = false
                    movie?.resume()
                }
            }
        }
        guard let p = window, let view = p.contentView else { return }
        if movie?.failed == true {
            unavailable = true
            close()
            return
        }
        // The player may report its presentation size only after the first layout.
        movie?.fitVideo()
        if p.frame != rect {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            p.setFrame(rect, display: true)
            layout(view, rect)
            CATransaction.commit()
        }
        // Decode time is not playback time. Don't count loading or a paused handoff.
        guard let t = movie?.elapsed ?? motion?.elapsed, t.isFinite else { return }
        if t >= duration - 0.001 {
            close()
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if playing == .whale {
            playing.caption(labels, rect: rect, time: t)
        } else if playing == .dragon {
            for (index, label) in labels.enumerated() {
                let start = [0.56, 0.87, 1.04][index]
                let a = min(1, max(0, (t - start) / 0.52))
                label.opacity = Float(a * a * (3 - 2 * a))
                label.setAffineTransform(CGAffineTransform(translationX: 0, y: -12 * (1 - a) * (1 - a)))
            }
        }
        CATransaction.commit()
        let fadeLength = playing == .video ? 0.18 : 0.62
        let fade = duration - fadeLength
        if t > fade {
            let u = min(1, (t - fade) / fadeLength)
            p.alphaValue = 1 - u * u * (3 - 2 * u)
        }
    }
    private func layout(_ view: NSView, _ rect: CGRect) {
        let edge = NSScreen.screens.contains { $0.frame == rect || $0.visibleFrame == rect }
        view.layer?.cornerRadius = edge ? 0 : 18
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        guard playing == .dragon else { return }
        let w = rect.width, h = rect.height
        let narrow = w / h < 1.14
        let unit = min(w / 1100, h / 670) * CGFloat(narrow ? 1.25 : 1)
        let x = w * 0.075
        let y = h * (narrow ? 0.18 : 0.48)
        let strings = ["Codex", subtitle(playingID), "✦    S T A R F A L L     ───    0 2"]
        for (index, label) in labels.enumerated() {
            let size = [82.0, 18, 10][index] * unit
            let font = NSFont.systemFont(ofSize: size, weight: index == 0 ? .bold : .medium)
            let color = NSColor(calibratedRed: 0.97, green: 0.96, blue: 1, alpha: index == 0 ? 1 : 0.87)
            label.string = NSAttributedString(
                string: strings[index],
                attributes: [.font: font, .foregroundColor: color, .kern: [-2.8, 2.6, 0.7][index] * unit])
            label.contentsScale = view.window?.backingScaleFactor ?? 2
            label.frame = CGRect(
                x: x, y: index == 2 ? h * 0.068 : y - [0, 33][index] * unit, width: w * 0.84, height: size * 1.36)
            label.isHidden = index == 2 && narrow
        }
    }
    private func show(_ rect: CGRect, _ id: CGWindowID) {
        guard let item = library.installed[playingID] else { close(); return }
        duration = item.duration
        let files = library.files(playingID)
        let frame = NSRect(origin: .zero, size: rect.size)
        let view: NSView
        if playing == .video, let url = files["Video"] {
            let video = SkinMovie(frame: frame, url: url, speed: rate(playingID))
            video.skip = { [weak self] in self?.close() }
            view = video
        } else if let renderer = SkinRenderer(speed: rate(playingID), theme: playing, files: files) {
            self.motion = renderer
            let canvas = SkinCanvas(frame: frame, device: renderer.device)
            canvas.skip = { [weak self] in self?.close() }
            canvas.preferredFramesPerSecond = 60
            canvas.colorPixelFormat = .bgra8Unorm
            canvas.delegate = renderer
            view = canvas
        } else {
            unavailable = true; close(); return
        }
        let p = NSPanel(
            contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false,
            screen: nil)
        p.setFrame(rect, display: false)
        p.isReleasedWhenClosed = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.level = .normal
        p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        view.wantsLayer = true
        p.contentView = view
        for _ in 0..<playing.layerCount {
            let label = CATextLayer()
            label.opacity = 0
            label.shadowColor = NSColor.black.cgColor
            label.shadowRadius = 9
            label.shadowOpacity = 0.55
            label.shadowOffset = CGSize(width: 0, height: -1)
            view.layer?.addSublayer(label)
            labels.append(label)
        }
        layout(view, rect)
        window = p

        p.order(.above, relativeTo: Int(id))
        (view as? SkinCanvas)?.draw()
        movie?.resume()
        library.record(session?.preview == nil ? .play : .preview, item: library.installed[playingID])
    }
    private func close() {
        tracking?.invalidate()
        tracking = nil
        session = nil
        (window?.contentView as? SkinCanvas)?.isPaused = true
        movie?.pause()
        motion = nil
        labels = []

        window?.orderOut(nil)
        window = nil
    }
}

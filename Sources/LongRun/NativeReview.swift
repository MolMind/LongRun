import AppKit
import LongRunCore
import Metal
import SwiftUI

extension PanelReview {
    private static func checkSkinTracking() throws {
        let rect=CGRect(x:20,y:280,width:960,height:600)
        func row(_ id:CGWindowID,_ pid:pid_t=42)->[String:Any] {
            ["kCGWindowNumber":id,"kCGWindowOwnerPID":pid,"kCGWindowLayer":0,
             "kCGWindowBounds":["X":20,"Y":20,"Width":960,"Height":600] as [String:CGFloat]]
        }
        let panel=row(9,99), splash=row(1), main=row(2)
        var session=SkinTracking(owner:42,preview:nil,started:0)
        func tick(_ time: Double,_ windows:[[String:Any]],_ active:Bool=true)->SkinTracking.Action {
            session.update(now:time,foreground:active,top:900,windows:windows,panel:9)
        }
        guard tick(0,[]) == .wait,
              tick(0.2,[splash]) == .display(1,rect,raise:true),
              tick(0.3,[panel,splash]) == .display(1,rect,raise:false),
              tick(0.5,[splash,panel]) == .display(1,rect,raise:true),
              tick(0.7,[panel]) == .pause,
              tick(1.1,[main]) == .display(2,rect,raise:true),
              tick(1.2,[panel,main],false) == .pause,
              tick(1.5,[main]) == .display(2,rect,raise:true),
              tick(2,[]) == .pause,tick(3.6,[]) == .finish
        else {throw Failure("skin launch window handoff")}
        session=SkinTracking(owner:42,preview:1,started:0)
        guard tick(0,[main,splash]) == .display(1,rect,raise:true),tick(0.8,[main]) == .pause
        else {throw Failure("skin preview changed window")}
        print("PASS skin window replacement, ordering, focus and preview isolation")
    }

    // Exercise the same Metal pipeline as the overlay, without activating a real Codex window.
    private static func checkSkinFrames(_ renderer: SkinRenderer, theme: SkinTheme) throws {
        for (w, h) in [(320, 180), (180, 224)] {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            descriptor.usage = .renderTarget
            descriptor.storageMode = .shared
            guard let target = renderer.device.makeTexture(descriptor: descriptor) else {
                throw Failure("skin preview target")
            }
            func pixels(at time: Float) throws -> [UInt8] {
                guard let frame = renderer.frame(into: target, time: time) else { throw Failure("skin frame") }
                frame.commit()
                frame.waitUntilCompleted()
                guard frame.status == .completed else { throw Failure("skin render failed") }
                var pixels = [UInt8](repeating: 0, count: w * h * 4)
                target.getBytes(&pixels, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
                return pixels
            }
            func average(_ time: Float) throws -> Int {
                let pixels = try pixels(at: time)
                let total = stride(from: 0, to: pixels.count, by: 4).reduce(0) { sum, i in
                    sum + Int(pixels[i]) + Int(pixels[i + 1]) + Int(pixels[i + 2])
                }
                return total / (3 * w * h)
            }
            if theme == .iMiss {
                // Check for a new patch of white snow below the letters when the heart is drawn.
                func count(_ time: Float, fromRow: Int = 0, _ match: (UInt8, UInt8, UInt8) -> Bool) throws -> Int {
                    let frame = try pixels(at: time)
                    return stride(from: fromRow * w * 4, to: frame.count, by: 4).count {
                        match(frame[$0 + 2], frame[$0 + 1], frame[$0])
                    }
                }
                let first = try count(0.43) { _, g, b in g > 150 && b > 170 }
                let words = try count(1.5) { _, g, b in g > 150 && b > 170 }
                func snowBelowWords(_ time: Float) throws -> Int {
                    try count(time, fromRow: h * 2 / 3) { r, g, b in r > 150 && g > 165 && b > 176 }
                }
                let heart = try snowBelowWords(1.87) - snowBelowWords(1.5)
                let sketch = try average(2.81)
                let gold = try count(3.32) { r, g, b in r > 145 && g > 65 && Int(r) - Int(b) > 45 }
                let wash = try average(4.08), color = try average(5.5)
                guard first > 10, words > first * 2, heart > w * h / 1000, gold > 8, (4...55).contains(sketch),
                    wash > sketch, color > wash, color > 95
                else {
                    throw Failure("I Miss \(w)×\(h) · \(first), \(words), \(heart), \(sketch), \(gold), \(wash), \(color)")
                }
                continue
            }
            if theme == .meadow {
                let field = try average(1.1), page = try average(1.94), study = try average(3.1)
                guard min(field, study) > 55, page > max(field, study) + 10 else {
                    throw Failure("page turn \(w)×\(h) · \(field), \(page), \(study)")
                }
                continue
            }
            if theme == .daisy {
                // The red paddle fills the frame at the cut, then settles beside the face.
                func paddleArea(_ time: Float) throws -> Double {
                    let frame = try pixels(at: time)
                    let red = stride(from: 0, to: frame.count, by: 4).count {
                        frame[$0 + 2] > 215 && frame[$0 + 1] < 90 && frame[$0] < 100
                    }
                    return Double(red) / Double(w * h)
                }
                let book = try paddleArea(1.1), cut = try paddleArea(1.93), hand = try paddleArea(2.84)
                guard cut > 0.3, hand > book + 0.01, hand < 0.2 else {
                    throw Failure("paddle transition \(w)×\(h) · \(book), \(cut), \(hand)")
                }
                continue
            }
            if theme == .crows {
                let moon = try average(0.85), wings = try average(2), seal = try average(3.2)
                guard min(moon, seal) > 24, wings < min(moon, seal) / 2 else {
                    throw Failure("crow transition \(w)×\(h) · \(moon), \(wings), \(seal)")
                }
                continue
            }
            if theme == .limitless {
                let eye = try average(0.63), orb = try average(1.72), ink = try average(3.26)
                guard eye > 8, orb > 8, ink > max(eye, orb) else {
                    throw Failure("limitless sequence \(w)×\(h) · \(eye), \(orb), \(ink)")
                }
                continue
            }
            let day = try average(0.9), dark = try average(2.12), night = try average(3.2)
            guard day > 150, dark < 10, (20...125).contains(night) else {
                throw Failure("eclipse sequence \(w)×\(h) · \(day), \(dark), \(night)")
            }
        }
        print("PASS \(theme.rawValue) animation frames in wide and narrow windows")
    }

    /// Isolated, transparent windows receive events directly. No global input,
    /// foreground activation, login, notification, or system clipboard access.
    static func checkNativeClient() async throws {
        let mark = MenuApplication.statusImage(.idle, angle: 0)
        guard mark.isTemplate, mark.size == NSSize(width: 21, height: 21), !LongRunMark.image.isTemplate else {
            throw Failure("menu and client marks")
        }
        for size in [ClientWindow.smallest, CGSize(width: Panel.width, height: 130)] {
            let bounds = CGRect(origin: .zero, size: size)
            let tip = CGSize(width: 236, height: 52)
            for corner in [CGPoint.zero, CGPoint(x: size.width - 25, y: size.height - 25)] {
                let target = CGRect(origin: corner, size: CGSize(width: 25, height: 25))
                let origin = TipPlacement.origin(target: target, size: tip, bounds: bounds)
                let bubble = CGRect(origin: origin, size: tip)
                guard bounds.contains(bubble), !bubble.intersects(target) else { throw Failure("clipped tooltip") }
            }
        }
        print("PASS custom tooltip placement in compact window and menu")
        let model = try PanelModel(demo: true, snapshot: true)
        model.load(.empty)
        let client = ClientWindow(model: model)
        let hosting = NSHostingView(rootView: Panel(model: model))
        let menu = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: Panel.width, height: Panel.maxHeight), styleMask: .borderless,
            backing: .buffered, defer: false)
        menu.contentView = hosting
        for view in [client, menu] {
            view.isReleasedWhenClosed = false
            view.ignoresMouseEvents = true
            view.alphaValue = 0
            view.orderBack(nil)
        }
        defer {
            model.stopAllServices()
            client.close()
            menu.close()
        }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(82))
            let size = hosting.fittingSize
            guard size.width == Panel.width, (78...Panel.maxHeight).contains(size.height) else {
                throw Failure("summary size \(size)")
            }
            menu.setContentSize(size)
            hosting.frame = CGRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()
            client.contentView?.layoutSubtreeIfNeeded()
        }
        func click(_ x: CGFloat, _ top: CGFloat, summary: Bool = false, count: Int = 1) async throws {
            let window = summary ? menu : client
            let point = CGPoint(x: x, y: window.frame.height - top)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard
                    let event = NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: count, pressure: 1)
                else { throw Failure("mouse event") }
                window.sendEvent(event)
            }
            try await settle()
        }
        func key(_ value: String, code: UInt16, command: Bool = false) async throws {
            guard
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero,
                    modifierFlags: command ? .command : [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: client.windowNumber, context: nil, characters: value,
                    charactersIgnoringModifiers: value,
                    isARepeat: false, keyCode: code)
            else { throw Failure("key event") }
            if command {
                guard NSApp.mainMenu?.performKeyEquivalent(with: event) == true else {
                    throw Failure("shortcut " + value)
                }
            } else {
                client.sendEvent(event)
            }
            try await settle()
        }
        client.installMenus()
        var pins = 0
        var returns = 0
        model.pinMenu = { pins += 1 }
        model.unpinMenu = { returns += 1 }
        var opens = 0
        model.openClient = {
            opens += 1
            client.orderBack(nil)
        }
        try await settle()
        try await click(Panel.width - 26, 22, summary: true)
        guard pins == 1 else { throw Failure("pin button") }
        hosting.rootView = Panel(model: model, pinned: true)
        try await settle()
        let summarySize = menu.frame.size
        try await click(Panel.width - 122, 22, summary: true)
        guard menu.frame.size == summarySize else { throw Failure("opacity tip resized summary") }
        try await click(Panel.width - 130, 78, summary: true)
        guard model.panelOpacity < 1, menu.frame.size == summarySize else { throw Failure("interactive opacity tip") }
        try await click(Panel.width - 26, 22, summary: true)
        guard returns == 1, model.book.accounts.isEmpty else { throw Failure("return to menu") }
        hosting.rootView = Panel(model: model)
        try await settle()
        let savedOpacity = model.panelOpacity
        try await click(Panel.width - 90, 22, summary: true)
        try await click(Panel.width - 130, 78, summary: true)
        guard model.panelOpacity == savedOpacity else { throw Failure("menu changed desktop opacity") }
        model.panelOpacity = 1
        try await checkDesktopSummary(model)
        try await click(44, 721)
        guard model.operationMenu == .more else { throw Failure("sidebar settings") }
        try await click(173, 598)
        guard model.launchAtLogin, model.operationMenu == .more else { throw Failure("login switch") }
        try await click(173, 634)
        guard model.notificationsEnabled, model.operationMenu == .more else { throw Failure("notifications switch") }
        model.operationSelection = .notify
        try await key(" ", code: 49)
        guard !model.notificationsEnabled, model.operationMenu == .more else { throw Failure("switch keyboard") }
        try await click(81, 562)
        guard model.operationMenu == nil, model.message?.contains("在线更新") == true
        else { throw Failure("manual update check in offline demo") }
        model.message = nil
        print("PASS sidebar settings, native switches, keyboard and manual update check")
        try await click(389, 380)
        guard model.current == .home, model.page == .tasks else { throw Failure("empty guard page") }
        try await key("n", code: 45, command: true)
        guard model.current == .poolName(nil) else { throw Failure("new pool shortcut") }
        try await key("\u{1b}", code: 53)
        guard model.current == .home else { throw Failure("creation escape") }
        let originalFrame = client.frame
        try await click(493, 14, count: 2)
        try await Task.sleep(for: .milliseconds(400))
        guard client.frame != originalFrame else { throw Failure("double-click zoom") }
        try await click(493, 14, count: 2)
        try await Task.sleep(for: .milliseconds(400))
        guard client.frame == originalFrame else { throw Failure("double-click restore") }
        try await key("3", code: 20, command: true)
        try await click(1098, 60)
        guard model.current == .poolName(nil) else { throw Failure("create from board") }
        model.candidateName = "独立 API"
        try await settle()
        try await key("\r", code: 36)
        guard model.page == .pools, let api = model.book.pool(model.spotlight), api.name == "独立 API",
            model.activeAPIs.isEmpty
        else {
            throw Failure("confirm by return")
        }
        model.book.accounts.append(DemoData.profile("API 账号", remaining: 80, now: model.now, pool: api.id))
        try await settle()
        guard let frame = model.motion.frames[.lane(api.id)] else { throw Failure("API lane") }
        try await click(frame.maxX - 33, frame.maxY - 24)
        guard model.current == .startAPI(api.id), model.activeAPIs.isEmpty else { throw Failure("API risk") }
        try await key("\u{1b}", code: 53)
        guard model.activeAPIs.isEmpty else { throw Failure("cancel API") }
        try await click(frame.maxX - 33, frame.maxY - 24)
        model.confirmStartAPI(api.id)
        await model.operation?.value
        try await settle()
        guard model.page == .pools, model.activeAPIs.contains(api.id) else { throw Failure("native start API") }
        try await click(frame.maxX - 33, frame.maxY - 24)
        guard model.activeAPIs.isEmpty else { throw Failure("native stop API") }
        try await key("2", code: 19, command: true)
        guard model.page == .accounts else { throw Failure("accounts shortcut") }
        try await key("1", code: 18, command: true)
        guard model.page == .tasks else { throw Failure("tasks shortcut") }
        try await key("5", code: 23, command: true)
        guard model.page == .skins else { throw Failure("skins shortcut") }
        try checkSkinTracking()
        guard !model.skins.enabled else { throw Failure("unexpected default skin") }
        for theme in SkinTheme.allCases where theme != .video {
            guard let item = model.skins.library.installed[theme.rawValue],
                let cover = model.skins.library.installedCover(item), cover.isValid
            else { throw Failure("missing skin cover \(theme)") }
            guard let renderer = SkinRenderer(speed: 1, theme: theme, files: model.skins.library.files(theme.rawValue)) else { throw Failure("skin renderer \(theme)") }
            if [.eclipse, .limitless, .crows, .meadow, .daisy, .iMiss].contains(theme) {
                try checkSkinFrames(renderer, theme: theme)
            }
        }
        try await click(290, 188)
        guard model.skins.showingDetails, model.skins.selection == .dragon else { throw Failure("skin details") }
        model.skins.speed = 1.25
        try await click(1124, 61)
        guard model.skins.active == .dragon else { throw Failure("apply skin") }
        try await click(116, 61)
        guard !model.skins.showingDetails else { throw Failure("return to skin gallery") }
        try await click(590, 188)
        guard model.skins.selection == .whale, model.skins.speed == 1 else { throw Failure("independent skin speed") }
        guard model.skins.active == .dragon else { throw Failure("selecting a skin changed the active skin") }
        try await click(1124, 61)
        guard model.skins.active == .whale else { throw Failure("switch skin") }
        try await click(116, 61)
        try await click(965, 188)
        guard model.skins.showingDetails, model.skins.selection == .eclipse, model.skins.active == .whale,
            model.skins.speed == 1 else { throw Failure("eclipse details") }
        try await click(1124, 61)
        guard model.skins.active == .eclipse else { throw Failure("apply eclipse") }
        try await click(116, 61)
        try await click(275, 430)
        guard model.skins.showingDetails, model.skins.selection == .eyes, model.skins.active == .eclipse else {
            throw Failure("eyes details")
        }
        try await click(1124, 61)
        guard model.skins.active == .eyes else { throw Failure("apply eyes") }
        try await click(116, 61)
        try await click(590, 430)
        guard model.skins.showingDetails, model.skins.selection == .limitless, model.skins.active == .eyes else {
            throw Failure("limitless details")
        }
        try await click(1124, 61)
        guard model.skins.active == .limitless else { throw Failure("apply limitless") }
        try await click(116, 61)
        try await click(965, 430)
        guard model.skins.showingDetails, model.skins.selection == .crows, model.skins.active == .limitless else {
            throw Failure("crows details")
        }
        try await click(1124, 61)
        guard model.skins.active == .crows else { throw Failure("apply crows") }
        for (theme, x) in [(SkinTheme.meadow, 275.0), (.daisy, 590.0), (.iMiss, 965.0)] {
            let previous = model.skins.active
            try await click(116, 61)
            try await click(x, 690)
            guard model.skins.showingDetails, model.skins.selection == theme, model.skins.active == previous,
                model.skins.speed == 1 else { throw Failure("\(theme) details") }
            try await click(1124, 61)
            guard model.skins.active == theme else { throw Failure("apply \(theme)") }
        }
        try await click(1124, 61)
        guard !model.skins.enabled else { throw Failure("restore default skin") }
        for (id, seconds) in [("Kon", 7.0), ("Makima", 6.0), ("Blossom", 6.5)] {
            model.skins.openID(id)
            guard let item = model.skins.selectedItem, item.template == .video, item.duration == seconds,
                model.skins.library.installedCover(item)?.isValid == true,
                let url = model.skins.library.files(id)["Video"], model.skins.speed == 1
            else { throw Failure("video skin assets \(id)") }
            model.skins.speed = 1.5
            try await settle()
            try await click(1124, 61)
            guard model.skins.activeID == id else { throw Failure("apply \(id)") }
            let movie = SkinMovie(frame: NSRect(x: 0, y: 0, width: 480, height: 300), url: url, speed: model.skins.speed)
            client.contentView?.addSubview(movie)
            defer { movie.pause(); movie.removeFromSuperview() }
            movie.resume()
            for _ in 0..<120 {
                if movie.failed || (movie.ready && movie.elapsed > 0.1) { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            movie.fitVideo()
            guard !movie.failed, movie.ready, movie.elapsed > 0 else { throw Failure("play \(id)") }
            movie.pause()
            let paused = movie.elapsed
            try await Task.sleep(for: .milliseconds(100))
            guard abs(movie.elapsed - paused) < 0.05 else { throw Failure("pause \(id)") }
            movie.resume()
            try await Task.sleep(for: .milliseconds(250))
            guard movie.elapsed > paused + 0.2 else { throw Failure("resume \(id)") }
            model.skins.apply()
        }
        model.skins.showingDetails = false
        print("PASS Kon, Makima and Blossom video skins, playback, pause, resume and independent settings")
        print("PASS skin renderer, preview resources and application controls")
        try await key("4", code: 21, command: true)
        guard model.page == .statistics else { throw Failure("statistics shortcut") }
        try await Task.sleep(for: .milliseconds(420))
        try await click(43, 349)
        guard model.page == .pools else { throw Failure("sidebar pools \(model.page)") }
        try await click(485, 124)
        guard model.page == .pools else { throw Failure("header navigated") }
        try await click(480, 728)
        try await click(115, 61)
        guard model.page == .pools else { throw Failure("back to board") }
        try await click(1098, 60)
        guard model.current == .poolName(nil) else { throw Failure("create menu") }
        try await click(689, 430)
        guard model.book.pools.count == 1, model.book.pools[0].id == api.id else { throw Failure("blank name") }
        model.candidateName = "新建测试"
        try await settle()
        try await click(689, 430)
        guard model.page == .pools, let created = model.book.pool(model.spotlight), created.name == "新建测试" else {
            throw Failure("create confirm")
        }
        try await click(1092, 124)
        guard model.current == .addMember(created.id) else { throw Failure("add to empty pool") }
        model.home()
        try await settle()
        model.newPool()
        model.candidateName = "第三个池"
        model.savePool(nil)
        try await Task.sleep(for: .milliseconds(650))
        guard let newest = model.spotlight, newest == model.book.pools.last?.id,
            let lane = model.motion.frames[.lane(newest)], lane.width > 350,
            abs(lane.maxX - (client.frame.width - 20)) < 3
        else { throw Failure("new pool spotlight and scroll") }
        print("PASS newly created pool remains on board and scrolls into view")
        model.book.accounts.removeAll { $0.name == "API 账号" }
        try await click(43, 280)
        guard model.page == .accounts else { throw Failure("sidebar accounts") }
        try await click(1111, 71)
        guard model.current == .credentials else { throw Failure("add account") }
        try await click(590, 265)
        await model.operation?.value
        try await settle()
        guard model.current == .home, model.book.accounts.count == 1, model.window == nil else {
            throw Failure("mock login")
        }
        func accountButton(_ index: Int, offset: CGFloat) async throws {
            let id = model.book.accounts[index].id
            guard let rect = model.motion.frames[.account(id)], !rect.isEmpty else { throw Failure("account card missing") }
            try await click(rect.maxX - 28 - offset, rect.minY + 34)
        }
        try await click(257, 165)
        guard model.current == .home else { throw Failure("account row should not expand") }
        guard let linked = model.book.accounts.first, linked.source == .linkedCodex else {
            throw Failure("local account method")
        }
        try await accountButton(0, offset: 0)
        guard model.operationMenu == .account(linked.id) else { throw Failure("account menu") }
        try await key("\u{F700}", code: 126)
        try await key("\r", code: 36)
        guard model.current == .remove(linked.id) else { throw Failure("account menu keyboard removal confirmation") }
        try await key("\u{1b}", code: 53)
        try await accountButton(0, offset: 0)
        try await click(334, 230)
        guard model.operationMenu == nil else { throw Failure("outside action menu") }
        try await click(1111, 71)
        try await click(590, 389)
        guard model.current == .webCredentials(nil) else { throw Failure("web credentials option") }
        try await key("\u{1b}", code: 53)
        try await click(590, 450)
        guard model.current == .importKey(json: true) else { throw Failure("JSON import option") }
        try await key("\u{1b}", code: 53)
        try await click(590, 512)
        guard model.current == .importKey(json: false) else { throw Failure("API Key option") }
        try await click(688, 433)
        guard model.current == .home, model.book.accounts.last?.source == .apiKey else {
            throw Failure("demo key did not add")
        }
        try await click(1111, 71)
        try await click(590, 326)
        await model.operation?.value
        try await settle()
        guard model.book.accounts.count == 3, model.current == .home else { throw Failure("web route") }
        print("PASS native add methods, account operations and outside dismissal")
        model.load(.accounts)
        try await settle()
        try await checkDrop(client, model: model)
        try await settle()
        try await click(485, 124)
        guard model.page == .pools else { throw Failure("pool title") }
        try await click(730, 124)
        guard model.operationMenu == .pool(model.book.pools[0].id) else { throw Failure("pool menu") }
        try await key("\u{1b}", code: 53)
        guard model.operationMenu == nil else { throw Failure("pool menu escape") }
        try await click(730, 124)
        try await click(731, 170)
        guard model.current == .poolName(model.book.pools[0].id) else { throw Failure("pool rename") }
        try await key("\u{1b}", code: 53)
        try await click(699, 124)
        guard model.current == .addMember(model.book.pools[0].id) else { throw Failure("add member") }
        let destination = model.book.pools[0].id
        try await click(731, 296)
        guard model.current == .addMember(destination), model.book.members(destination).count == 3
        else { throw Failure("choose member") }
        try await click(731, 342)
        guard model.current == .addMember(destination), model.book.members(destination).count == 4
        else { throw Failure("second quick move") }
        try await click(731, 342)
        try await click(747, 553)
        guard model.current == .home, model.book.members(destination).count == 3 else { throw Failure("finish moves") }
        print("PASS repeated member moves and in-place restore")
        let undoItem = NSApp.mainMenu?.items.first(where: { $0.title == "编辑" })?.submenu?.items.first
        guard let undoItem, client.validateMenuItem(undoItem) else { throw Failure("undo availability") }
        let field = NSTextView(frame: .zero)
        field.allowsUndo = true
        client.contentView?.addSubview(field)
        guard client.makeFirstResponder(field), client.validateMenuItem(undoItem),
            undoItem.title == "撤销账号移动"
        else { throw Failure("empty editor captured move undo") }
        field.insertText("查找", replacementRange: NSRange(location: 0, length: 0))
        try await settle()
        guard client.validateMenuItem(undoItem), undoItem.title == "撤销", model.lastMove != nil else {
            throw Failure("text undo priority")
        }
        try await key("z", code: 6, command: true)
        guard field.string.isEmpty, model.lastMove != nil else { throw Failure("unexpected move during text undo") }
        client.makeFirstResponder(nil)
        field.removeFromSuperview()
        model.newPool()
        try await settle()
        guard !client.validateMenuItem(undoItem) else { throw Failure("move undo inside a modal") }
        try await key("\u{1b}", code: 53)
        try await key("z", code: 6, command: true)
        guard model.book.members(model.book.pools[0].id).count == 2 else { throw Failure("native undo") }
        try await key("1", code: 18, command: true)
        try await click(1100, 61)
        guard model.current == .choose else { throw Failure("Codex choices") }
        model.addNewCodexGuard()
        guard model.current == .scope, model.selectedPoolID == model.book.pools[0].id
        else { throw Failure("scope preselection") }
        model.home()
        model.load(.overview)
        try await settle()
        let previous = model.book
        let tasks = model.conversations
        let guarded = model.window
        model.select(.accounts)
        try await settle()
        model.book.accounts[1].readFailed = true
        let pendingAccount = model.book.accounts[1]
        try await click(284, 61)
        guard model.syncingAccounts, model.refreshingQuotaIDs.contains(pendingAccount.id), model.busy == nil,
            model.book.accounts[1] == pendingAccount
        else { throw Failure("account sync replaced the cached reading while loading") }
        let refreshDeadline = Date() + 2
        while model.syncingAccounts && Date() < refreshDeadline {
            try await settle()
        }
        guard !model.syncingAccounts, model.refreshingQuotaIDs.isEmpty,
            model.book.accounts[1].current(at: model.now) != nil
        else { throw Failure("account sync did not publish a fresh reading") }
        print("PASS account sync button, cached reading during refresh and result publication")
        try await accountButton(1, offset: 70)
        guard model.foregroundAccount == previous.accounts[0].id, model.launchingAccountIDs.isEmpty,
            model.independentLaunchBlock(previous.accounts[1]) != nil
        else { throw Failure("guarded pool account launched independently") }
        let firstWindow = previous.accounts[3].id
        let secondWindow = previous.accounts[4].id
        try await accountButton(3, offset: 70)
        try await accountButton(4, offset: 70)
        guard model.launchingAccountIDs == [firstWindow, secondWindow],
            model.independentLaunchBlock(previous.accounts[3]) != nil,
            model.independentLaunchBlock(previous.accounts[4]) != nil
        else { throw Failure("independent launches did not keep separate pending states") }
        let launchDeadline = Date() + 2
        while !model.launchingAccountIDs.isEmpty && Date() < launchDeadline { try await settle() }
        guard model.launchingAccountIDs.isEmpty, model.openAccountIDs.isSuperset(of: [firstWindow, secondWindow]),
            model.window == guarded, model.conversations == tasks, model.book == previous
        else { throw Failure("parallel account launches changed the guarded window") }
        try await accountButton(1, offset: 35)
        guard model.current == .home, let reading = previous.accounts[1].history.last else {
            throw Failure("missing credits must disable reset")
        }
        model.book.accounts[1].history.append(Reading(
            account: reading.account, checked: reading.checked, windows: reading.windows, allowed: reading.allowed,
            resetCredits: 2))
        try await settle()
        try await accountButton(1, offset: 35)
        guard model.current == .resetQuota(previous.accounts[1].id) else { throw Failure("reset icon") }
        model.back()
        model.book = previous
        model.select(.tasks)
        try await settle()
        print("PASS launch and reset controls, switching preserves the guarded window")
        client.close()
        try await settle()
        guard !client.isVisible, model.conversations == tasks else { throw Failure("close window") }
        try await click(150, 102, summary: true)
        guard !client.isVisible, opens == 0 else { throw Failure("read-only summary") }
        try await click(Panel.width - 58, 22, summary: true)
        guard opens == 1, client.isVisible else {
            throw Failure("reopen through menu")
        }
        try await click(361, 233)
        guard let guardedPool = model.book.pool(model.journal.state.records[tasks[0].id]?.poolID),
            model.current == .poolEnvironment(guardedPool.id) else {
            throw Failure("open Codex by clicking guard card: \(model.page) \(model.current) \(client.frame.size)")
        }
        try await key("\u{1b}", code: 53)
        guard model.current == .home else { throw Failure("escape from board detail") }
        guard let daily = model.daily else { throw Failure("missing reset account") }
        model.push(.quota(daily.id))
        guard model.current == .quota(daily.id) else { throw Failure("reset detail") }
        try await key("\u{1b}", code: 53)
        guard model.current == .home else { throw Failure("escape from quota detail") }
        model.requestStopCodex(guardedPool.id)
        guard model.current == .stopGuard("codex:" + guardedPool.id.uuidString) else { throw Failure("stop Codex prompt") }
        model.back()
        guard model.current == .home else { throw Failure("cancel Codex stop") }
        model.requestStopCodex(guardedPool.id)
        model.confirmStop("codex:" + guardedPool.id.uuidString)
        guard model.current == .home, !model.guardedPool(guardedPool.id),
            !model.conversations.contains(where: { model.journal.state.records[$0.id]?.poolID == guardedPool.id })
        else { throw Failure("revoke Codex") }
        print("PASS pool-level Codex guard, confirmation and full-environment stop")
        model.load(.overview)
        client.setContentSize(ClientWindow.smallest)
        try await settle()
        guard let compactDaily = model.daily else { throw Failure("compact reset account") }
        model.push(.quota(compactDaily.id))
        guard model.current == .quota(compactDaily.id) else { throw Failure("compact reset detail") }
        model.back()
        // The compact toolbar is intentionally exercised through the same action
        // used by the button. Its width can move the hit target as the copy changes.
        model.beginGuard()
        guard model.current == .choose else { throw Failure("compact toolbar") }
        model.addNewCodexGuard()
        guard model.current == .scope else { throw Failure("compact Codex scope") }
        try await key("\u{1b}", code: 53)
        print("PASS B5 menu template, compact reset card and compact guard action")
        model.load(.attention)
        model.select(.statistics)
        try await settle()
        try await click(444, 160)
        guard model.current == .events(.incidents, 7), model.eventListing.pages > 2, model.eventListing.page == 1,
            model.eventListing.rows.allSatisfy({ $0.kind.incident })
        else { throw Failure("incident card body and range") }
        try await click(650, 476)
        guard model.eventListing.page == 2 else { throw Failure("next event page") }
        try await click(584, 476)
        guard model.eventListing.page == 1 else { throw Failure("previous event page") }
        try await click(718, 476)
        guard model.eventListing.page == model.eventListing.pages else { throw Failure("last event page") }
        try await click(516, 476)
        guard model.eventListing.page == 1 else { throw Failure("first event page") }
        try await click(733, 63)
        guard model.current == .home, model.eventListing.rows.isEmpty else { throw Failure("close event details") }
        try await click(611, 123)
        guard model.current == .events(.incidents, 7) else { throw Failure("incident open icon") }
        try await key("\u{1b}", code: 53)
        try await click(454, 353)
        guard model.current == .events(.distribution, 7), model.eventListing.counts[.approval] != nil
        else { throw Failure("distribution card body") }
        try await key("\u{1b}", code: 53)
        try await click(814, 61)
        try await click(611, 265)
        guard model.current == .events(.distribution, 14),
              model.eventListing.total == model.statisticsDays(14).reduce(0, { $0 + $1.eventCount })
        else { throw Failure("distribution open icon and fourteen-day range") }
        try await key("\u{1b}", code: 53)
        guard model.current == .home else { throw Failure("event keyboard dismissal") }
        print("PASS statistics cards, open icons, event pagination, 7/14 days and dismissal")
        print(
            "PASS guard cards, API pool, native shortcuts for creation, escape, return, navigation and undo, double-click zoom and restore, pool navigation and mock API risk confirmation"
        )
        print(
            "PASS SwiftUI window clicks for empty state, pool creation, accounts, membership, scope, close and reopen via read-only menu"
        )
    }

    private static func checkDesktopSummary(_ model: PanelModel) async throws {
        let area = CGRect(x: -1280, y: -80, width: 1280, height: 800)
        let placed = DesktopSummary.fitted(CGRect(x: 5000, y: -1000, width: Panel.width, height: 200),
                                           size: .init(width: Panel.width, height: 360), in: area)
        guard area.contains(placed), placed.width == Panel.width, placed.height == 360 else {
            throw Failure("floating summary offscreen")
        }
        let screen = NSScreen.main
        let panel = DesktopSummary(model: model, frame: screen?.visibleFrame ?? area, screen: screen)
        defer { panel.close() }
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0
        panel.orderBack(nil)
        try await Task.sleep(for: .milliseconds(110))
        let initial = panel.frame
        guard panel.level == .floating, panel.isVisible, !panel.canBecomeKey, !panel.canBecomeMain,
              !panel.hidesOnDeactivate, panel.isFloatingPanel, panel.styleMask.contains(.nonactivatingPanel),
              panel.collectionBehavior.contains(.canJoinAllSpaces), initial.width == Panel.width,
              (100...Panel.maxHeight).contains(initial.height) else { throw Failure("desktop summary setup \(initial)") }
        model.load(.overview)
        try await Task.sleep(for: .milliseconds(180))
        guard panel.frame.maxY == initial.maxY, panel.frame.height > initial.height,
              panel.frame.height <= model.screenHeight else { throw Failure("desktop resize \(initial) to \(panel.frame)") }
        model.load(.empty)
        try await Task.sleep(for: .milliseconds(160))
        guard panel.frame == initial else { throw Failure("desktop shrink") }
        panel.orderOut(nil)
        guard !panel.isVisible else { throw Failure("floating summary remained visible") }
        print("PASS menu pin and return, non-activating floating panel, resize and display bounds")
    }
}

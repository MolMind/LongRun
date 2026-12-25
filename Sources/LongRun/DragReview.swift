import AppKit

extension PanelReview {
    /// Exercise the gesture recognizers and their destinations in the review window.
    /// No system cursor, drag session or shared pasteboard is involved.
    static func checkDrop(_ window: ClientWindow, model: PanelModel) async throws {
        let original = model.book
        let account = model.book.accounts[3]
        let first = model.book.pools[0].id
        let second = model.book.pools[1].id

        func drag(
            from start: CGPoint, to end: CGPoint, target: AccountTarget?, expected: UUID?, moving: UUID? = nil,
            escape: Bool = false, edge: Bool = false
        ) async throws {
            func send(_ type: NSEvent.EventType, at point: CGPoint) throws {
                guard
                    let event = NSEvent.mouseEvent(
                        with: type, location: CGPoint(x: point.x, y: window.frame.height - point.y), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
                else { throw Failure("drag event") }
                window.sendEvent(event)
            }
            try send(.leftMouseDown, at: start)
            try send(.leftMouseDragged, at: CGPoint(x: start.x + 10, y: start.y))
            try await Task.sleep(for: .milliseconds(30))
            try send(.leftMouseDragged, at: end)
            try await Task.sleep(for: .milliseconds(edge ? 830 : 40))
            guard model.motion.item?.id == (moving ?? account.id), model.motion.target == target else {
                throw Failure(
                    "drag from \(start) to \(end) source=\(model.motion.item?.id == (moving ?? account.id)) target=\(String(describing: model.motion.target))"
                )
            }
            if escape {
                guard
                    let event = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                        charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)
                else { throw Failure("escape event") }
                window.sendEvent(event)
                try send(.leftMouseDragged, at: end)
            }
            try send(.leftMouseUp, at: end)
            try await Task.sleep(for: .milliseconds(120))
            let createsPool = !escape && (target == .newLane || target == .newButton)
            guard model.motion.item == nil,
                model.book.accounts.first(where: { $0.id == account.id })?.poolID == expected,
                model.current == (createsPool ? .createForAccount(account.id) : .home)
            else {
                throw Failure("account membership or tap after drag to \(end)")
            }
        }

        model.select(.pools)
        try await Task.sleep(for: .milliseconds(160))
        func point(_ target: AccountTarget, _ y: CGFloat) throws -> CGPoint {
            guard let rect = model.motion.frames[target], !rect.isEmpty else { throw Failure("missing drop zone") }
            return CGPoint(x: rect.midX, y: rect.minY + y)
        }
        model.select(.accounts)
        try await Task.sleep(for: .milliseconds(230))
        let firstID = original.accounts[0].id
        let secondID = original.accounts[1].id
        guard let left = model.motion.frames[.account(firstID)], let right = model.motion.frames[.account(secondID)],
              right.minX > left.maxX else { throw Failure("account grid columns") }
        for (start, end, target) in [(left, right, secondID), (right, left, secondID)] {
            try await drag(from: CGPoint(x: start.minX + 24, y: start.minY + 34),
                           to: CGPoint(x: end.midX, y: end.midY), target: .account(target), expected: nil, moving: firstID)
            guard model.book.accounts[start == left ? 1 : 0].id == firstID else { throw Failure("account reorder") }
        }
        guard model.book == original else { throw Failure("account reorder changed membership") }
        print("PASS account grid drag forward and backward")
        model.select(.pools)
        try await Task.sleep(for: .milliseconds(240))
        let card = try point(.lane(nil), 132)
        let night = try point(.lane(first), 220)
        let daily = try point(.lane(second), 420)
        try await drag(from: card, to: point(.newButton, 16), target: .newButton, expected: nil)
        guard model.current == .createForAccount(account.id), model.book == original else {
            throw Failure("drag to create")
        }
        model.back()
        try await Task.sleep(for: .milliseconds(130))
        try await drag(
            from: point(.lane(first), 27), to: daily, target: .lane(second), expected: nil, moving: first, escape: true)
        guard model.book == original else { throw Failure("escape reordering") }
        try await drag(from: point(.lane(first), 27), to: daily, target: .lane(second), expected: nil, moving: first)
        guard model.book.pools.first?.id == second, model.book.accounts == original.accounts else {
            throw Failure("pool reorder")
        }
        try await drag(from: point(.lane(first), 27), to: night, target: .lane(second), expected: nil, moving: first)
        guard model.book == original else { throw Failure("reverse pool reorder") }
        try await drag(from: card, to: night, target: .lane(first), expected: nil, escape: true)
        try await drag(from: card, to: night, target: .lane(first), expected: first)
        try await drag(from: point(.lane(first), 132), to: daily, target: .lane(second), expected: second)
        try await drag(from: point(.lane(second), 132), to: card, target: .lane(nil), expected: nil)
        guard model.book == original else { throw Failure("board unassignment") }
        try await drag(from: card, to: daily, target: .lane(second), expected: second)
        model.undoMove()
        guard model.book == original else { throw Failure("board undo") }
        let third = try model.book.create(name: "屏外资源池")
        try await Task.sleep(for: .milliseconds(180))
        let edge = CGPoint(x: window.frame.width - 32, y: 300)
        try await drag(from: card, to: edge, target: .lane(third.id), expected: third.id, edge: true)
        model.undoMove()
        guard try point(.lane(nil), 132) == card else { throw Failure("unassigned column scrolled") }
        print("PASS drag to an offscreen pool while unassigned column stays fixed")
        for pool in model.book.pools { try model.book.delete(pool.id) }
        model.book.accounts = [account]
        let unpooled = model.book
        try await Task.sleep(for: .milliseconds(130))
        try await drag(from: card, to: .init(x: 970, y: 260), target: .newLane, expected: nil)
        guard model.current == .createForAccount(account.id), model.book == unpooled else {
            throw Failure("first task pool drop")
        }
        model.back()
        model.book = original
        model.select(.pools)
        print("PASS native pool reorder, cancel and reverse, drop to create")
        print("PASS card gesture to pool, blank area, first pool, unassign, undo and escape during drag")
    }
}

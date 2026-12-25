import AppKit
import Foundation
import LongRunCore
import LongRunAPI

extension PanelModel {
    func newPool() {
        candidateName = ""
        push(.poolName(nil))
    }

    func movePool(_ id: UUID, to destination: UUID) {
        guard id != destination, current == .home, page == .pools, busy == nil else { return }
        do { try commit { try $0.movePool(id, to: destination) } } catch { failure(error) }
    }

    func reorderAccount(_ drag: AccountDrag, to destination: UUID) {
        guard page == .accounts, let id = draggedAccount([drag]), id != destination else { return }
        do { try commit { try $0.moveAccount(id, to: destination) } } catch { failure(error) }
    }

    func editPool(_ pool: ResourcePool) {
        candidateName = pool.name
        push(.poolName(pool.id))
    }

    func newPoolForAccount(_ id: UUID) {
        candidateName = ""
        push(.createForAccount(id))
    }

    func savePool(_ existing: UUID?) {
        guard busy == nil else { return }
        do {
            if case .createForAccount(let id) = current {
                let (pool, assignment) = try commit { book in
                    let pool = try book.create(name: candidateName)
                    return (pool, try book.move(id, to: pool.id))
                }
                lastMove = assignment
                select(.pools)
                spotlight = pool.id
                flash("已新建资源池并移入账号", for: 8, undo: true)
                return
            }
            guard current == .poolName(existing) else { return }
            if let existing {
                try commit { try $0.rename(existing, to: candidateName) }
                back()
                return
            }
            let pool = try commit { try $0.create(name: candidateName) }
            select(.pools)
            spotlight = pool.id
        } catch { failure(error) }
    }

    func deletePool(_ id: UUID) {
        do {
            guard current == .deletePool(id), busy == nil else { return }
            guard !activeAPIs.contains(id), book.pool(id)?.mode != .api else { throw PoolIssue.activeService }
            guard !guardedPool(id) else { throw PoolIssue.apiGuardConflict }
            let deleted = book.pool(id)
            let count = book.members(id).count
            try commit { try $0.delete(id) }
            services.removeValue(forKey: id)?.stop()
            if selectedPoolID == id { selectedPoolID = nil }
            if windowPoolID == id { windowPoolID = nil }
            home()
            let note = count > 0 ? "，\(count) 个账号已回到未分配" : ""
            flash("已删除「\(deleted?.name ?? "资源池")」" + note)
        } catch { failure(error) }
    }

    func guardedPool(_ id: UUID) -> Bool {
        if journal.state.guards[id] != nil { return true }
        return journal.state.records.values.contains { record in
            if let bound = record.poolID { return bound == id }
            guard case .isolated(let account) = record.target.environment else { return false }
            return book.accounts.first { $0.id == account }?.poolID == id
        }
    }

    func guardSessionNames(for poolID: UUID) -> String? {
        let names = journal.state.records.values.compactMap { record -> String? in
            guard record.poolID == poolID else { return nil }
            return conversations.first(where: { $0.id == record.target.id })?.title
        }
        var unique: [String] = []
        for name in names where !unique.contains(name) { unique.append(name) }
        return unique.isEmpty ? nil : unique.joined(separator: "、")
    }

    func guardSessionCount(for poolID: UUID) -> Int {
        journal.state.records.values.filter { $0.poolID == poolID }.count
    }

    var freePools: [ResourcePool] {
        book.pools.filter {
            $0.mode == .codex && !activeAPIs.contains($0.id) && !guardedPool($0.id)
                && !guardMembers(in: $0.id).isEmpty
        }
    }

    func openPoolEnvironment(_ id: UUID) {
        guard book.pool(id) != nil else { return }
        push(.poolEnvironment(id))
    }

    func drag(_ profile: Profile) -> AccountDrag {
        AccountDrag(session: dragSession, id: profile.id, original: profile.poolID)
    }

    private func draggedAccount(_ items: [AccountDrag]) -> UUID? {
        guard items.count == 1, let item = items.first, item.session == dragSession,
            current == .home, busy == nil,
            let profile = book.accounts.first(where: { $0.id == item.id })
        else { return nil }
        guard item.original == profile.poolID else { failure(PoolIssue.outdated); return nil }
        return item.id
    }

    func dropToCreate(_ items: [AccountDrag]) -> Bool {
        guard let id = draggedAccount(items) else { return false }
        newPoolForAccount(id)
        return true
    }

    @discardableResult
    func accept(_ items: [AccountDrag], into destination: UUID?) -> Bool {
        guard let id = draggedAccount(items) else { return false }
        return move(id, to: destination)
    }

    @discardableResult
    func move(_ id: UUID, to pool: UUID?) -> Bool {
        guard busy == nil, let profile = book.accounts.first(where: { $0.id == id }) else { return false }
        do {
            guard let change = try commit({ try $0.move(id, to: pool) }) else {
                flash(pool == nil ? "账号已在未分配列表中" : "账号已在这个资源池中")
                return true
            }
            if case .addMember(let destination) = current {
                pendingMoves.removeAll { $0.accountID == id }
                if pool == destination { pendingMoves.append(change) }
                lastMove = pendingMoves.last
                message = nil
                return true
            }
            lastMove = change
            let whereTo = book.pool(pool).map { "已移至「\($0.name)」" } ?? "已移至未分配"
            let suffix = window == id ? "，当前任务不受影响" : ""
            flash(profile.displayName + " " + whereTo + suffix, for: 8, undo: true)
            return true
        } catch { failure(error); return false }
    }

    func undoMove() {
        guard let edit = lastMove, busy == nil, current == .home else { return }
        do {
            try commit { try $0.undo(edit) }
            lastMove = nil
            flash("已撤销移动")
        } catch { failure(error) }
    }

    func service(_ id: UUID) throws -> LocalAPI {
        guard book.pool(id) != nil else { throw PoolIssue.unknown }
        if let existing = services[id] { return existing }
        let api = LocalAPI { [weak self] time in
            guard let self, !self.guardedPool(id) else { return [] }
            let at = self.demo ? self.now : time
            return self.orderedMembers(id, at: at).map { member in
                let reading = member.current(at: at)
                return APIMember(id: member.id, available: reading?.usable(at: at, for: member.account) == true,
                                 reset: reading?.nextCheck)
            }
        }
        services[id] = api
        api.changed = { [weak self, weak api] in
            guard let self, let api, self.services[id] === api else { return }
            if api.address != nil {
                self.activeAPIs.insert(id)
            } else {
                self.activeAPIs.remove(id)
                self.clearCopiedKey(in: id)
            }
        }
        return api
    }

    func toggleAPI(_ id: UUID) {
        guard current == .home, busy == nil, book.pool(id) != nil else { return }
        if activeAPIs.contains(id) {
            services[id]?.stop()
            do { try commit { try $0.setMode(.codex, for: id) } } catch { failure(error) }
        } else if guardedPool(id) {
            failure(PoolIssue.apiGuardConflict)
        } else if book.members(id).isEmpty {
            failure(PoolIssue.apiNeedsAccount)
        } else {
            push(.startAPI(id))
        }
    }

    func confirmStartAPI(_ id: UUID) {
        guard current == .startAPI(id), busy == nil else { return }
        back()
        guard book.pool(id) != nil, !guardedPool(id), !book.members(id).isEmpty else { return }
        perform("正在启动本机 API") { [self] in
            try await service(id).start()
            guard activeAPIs.contains(id) else { return }
            try commit { try $0.setMode(.api, for: id) }
        }
    }

    func stopAllServices() {
        for api in services.values { api.stop() }
        services.removeAll()
        activeAPIs = []
        clearCopiedKey()
    }

    func refreshAPIs() {
        for id in activeAPIs where book.members(id).isEmpty { services[id]?.stop() }
    }

    func clearCopiedKey(in id: UUID? = nil) {
        guard let previous = copiedKey, id == nil || previous.pool == id else { return }
        copiedKey = nil
        if previous.board.changeCount == previous.change { previous.board.clearContents() }
    }

    func rotateKey(_ id: UUID) {
        do {
            try service(id).rotate()
            clearCopiedKey(in: id)
            if current == .resetKey(id) { back() }
            flash("已重置密钥")
        } catch { failure(error) }
    }

    func copy(_ secret: Bool, in id: UUID, to board: NSPasteboard = .general) {
        guard let value = secret ? services[id]?.secret : services[id]?.address else { flash("服务未启动。"); return }
        let item = NSPasteboardItem()
        item.setString(value, forType: .string)
        if secret {
            item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
            item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        }
        board.clearContents()
        guard board.writeObjects([item]) else { flash("复制失败"); return }
        if secret {
            let change = board.changeCount
            copiedKey = (id, board, change)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(60))
                if self?.copiedKey?.board === board && self?.copiedKey?.change == change {
                    self?.clearCopiedKey(in: id)
                }
            }
        }
        flash(secret ? "密钥已复制，60 秒后清除" : "地址已复制", for: 3)
    }
}

import AppKit
import Foundation
import LongRunCore
import LongRunCodex
import LongRunAPI
import SwiftUI

enum Page: Hashable, CaseIterable {
    case tasks, accounts, pools, statistics, skins
}

enum SummaryMode: String { case pools, accounts }

enum Route: Hashable {
    case events(EventScope, Int)
    case quota(UUID), resetQuota(UUID), home, choose, scope, addMember(UUID)
    case remove(UUID), poolName(UUID?), deletePool(UUID), resetKey(UUID)
    case poolEnvironment(UUID)
    case pairing, pairedPhones, webCredentials(UUID?)
    case loginChanged(UUID), cockpit([ProfileChoice]), importKey(json: Bool)
    case startAPI(UUID), credentials, stopGuard(String), task(String), createForAccount(UUID)

    var dialogWidth: CGFloat {
        switch self {
        case .events: 680
        case .scope, .choose: 550
        default: 434
        }
    }
}

struct Conversation: Identifiable, Equatable {
    var id: String { target.id }
    let target: Target
    let title: String
    var status: GuardStatus
    var note: String?
    var resumed: Date?
    var project = "其他项目"
    var recent: Date = .distantPast
}

/// A LongRun-owned isolated Codex process that can be selected as a guard
/// target. Sessions are discovered after the environment is selected.
struct CodexEnvironmentChoice: Identifiable, Equatable {
    let accountID: UUID
    let endpoint: Endpoint
    let poolID: UUID?
    let guardedPoolID: UUID?
    let sessionCount: Int

    var id: UUID { endpoint.instance }
    var isGuarded: Bool { guardedPoolID != nil }
}

@MainActor final class PanelModel: ObservableObject {
    let skins: LaunchSkin
    let demo: Bool
    let snapshot: Bool
    let journal: WatchJournal
    let accounts = Accounts()
    let webLogin = LoginPresenter()
    let dragSession = UUID()
    let motion = AccountMotion()
    var services: [UUID: LocalAPI] = [:]
    @Published var operationMenu: OperationTarget? {
        didSet {
            operationSelection = nil
            if operationMenu == .more { refreshSettings() }
        }
    }
    @Published var operationSelection: OperationTip?
    @Published var spotlight: UUID?
    @Published var page: Page = .tasks { didSet { if page != .pools { spotlight = nil } } }
    @Published var summaryMode: SummaryMode = .pools
    var pendingMoves: [Assignment] = []
    var moveOrigins: [UUID: UUID?] = [:]
    @Published var unassignedOnly = false
    @Published var search = ""
    @Published var taskFilter: TaskFilter = .all
    @Published var accountFilter: AccountFilter = .all
    @Published var lastMove: Assignment?
    @Published var showingUndo = false
    @Published var pendingGuard: Conversation?
    @Published var selectedCodexID: UUID?
    @Published var selectedMainCodex = false
    @Published var mainTurns: [MainTurn] = []
    @Published var detectedMainPool: UUID?
    var shouldChooseTurns: Bool {
        selectedMainCodex && !mainTurns.isEmpty && (changingMain != nil || detectedMainPool == nil || detectedMainPool != selectedPoolID)
    }
    @Published var selectedTurns = Set<String>()
    @Published var changingMain: CodexGuard?
    @Published var mainTurnHint: String?
    var mainCandidate: UUID?
    var recognizedMain: (pid: pid_t, start: Date, id: UUID?, checked: Date)?
    var preparingSpare = Set<UUID>()
    var nextPreparation = [UUID: Date]()
    var preparedSpares = [UUID: PreparedSpare]()
    var remoteOperations = Set<UUID>()
    @Published var codexChoiceRevision = UUID()
    @Published var activeAPIs = Set<UUID>()
    var openClient: (() -> Void)?
    let bookURL: URL?
    let appLease: FileLease?
    @Published var eventListing = EventListing()
    @Published var routes: [Route] = [] {
        didSet {
            if case .events(let scope, let range) = routes.last {
                eventListing = EventListing(days: statisticsDays(range), scope: scope)
            } else if case .events = oldValue.last {
                eventListing = EventListing()
            }
            if oldValue.contains(.pairing), !routes.contains(.pairing) {
                pairingImage = nil
                pairingInvitation = nil
                pairingService?.invalidateInvitation()
                pairingError = nil
            }
            if oldValue.contains(.choose) && !routes.contains(.choose) {
                recentLoad?.cancel()
                recentLoad = nil
                localCandidates = []
                recentCursor = nil
                loadingRecent = false
                recentError = false
            }
        }
    }
    @Published var book = Book()
    @Published var conversations: [Conversation] = []
    @Published var daily: Profile?
    @Published var foregroundAccount: UUID?
    @Published var launchingAccountIDs = Set<UUID>()
    @Published var openAccountIDs = Set<UUID>()
    var openingIsolatedIDs = Set<UUID>()
    @Published var window: UUID?
    @Published var windowPoolID: UUID?
    @Published var selectedPoolID: UUID?
    @Published var busy: String?
    @Published var message: String?
    @Published var pairingInvitation: PairInvitation?
    @Published var pairingImage: NSImage?
    @Published var pairedPhones: [PairedPhone] = []
    @Published var pairingError: String?
    var expiredLogins = Set<UUID>()
    /// Reauthorization requested by a guarded account failure. It does not
    /// change the user's normal “open on expiry” preference.
    var backgroundLogin = Set<UUID>()
    @Published var refreshingQuotaIDs = Set<UUID>()
    @Published var syncingAccounts = false
    @Published var modelUnavailableIDs = Set<UUID>()
    @Published var candidateName = ""
    @Published var guardCandidates: [Conversation] = []
    @Published var localCandidates: [Conversation] = []
    @Published var now = Date()
    var demoClockStart = Date()
    var grantTime: Date {
        if !demo { return Date() }
        return snapshot ? now : now + Date().timeIntervalSince(demoClockStart)
    }
    @Published var screenHeight = CGFloat(600)
    /// Opacity applies to panel surfaces only. Text and controls stay fully legible.
    @Published var panelOpacity = UserDefaults.standard.object(forKey: "LongRun.panelOpacity") as? Double ?? 1 {
        didSet {
            let value = min(1, max(0, panelOpacity))
            if panelOpacity != value { panelOpacity = value; return }
            if !demo { UserDefaults.standard.set(value, forKey: "LongRun.panelOpacity") }
        }
    }
    var scenario: DemoScenario?
    var copiedKey: (pool: UUID, board: NSPasteboard, change: Int)?
    var checkForUpdates: (() -> Void)?
    var systemSettings: (any SettingsAccess)?
    @Published var launchAtLogin = false
    @Published var notificationsEnabled = false
    @Published var changingSettings = Set<OperationTip>()
    var notificationRead: Task<Void, Never>?
    var online = true
    var connectionEpoch = UUID()
    var pendingWake = false
    var operation: Task<Void, Never>?
    var feedback: Task<Void, Never>?
    var updating = false
    var quotaSchedule = QuotaRefreshSchedule()
    @Published var rotatingPool: UUID?
    @Published var rotationNotes = [UUID: String]()
    @Published var retainedDrafts = [MainDraft]()

    func retainDraft(_ draft: MainDraft?) {
        guard let draft, !draft.text.isEmpty else { return }
        retainedDrafts.append(draft)
    }

    func returnToDraft(_ draft: MainDraft?, destination: Endpoint?, account: UUID? = nil) async {
        guard let draft, destination != nil || account == nil else { return }
        if await Desktop.restoreDraft(draft, destination: destination, account: account) {
            retainedDrafts.removeAll { $0.id == draft.id }
        } else if !draft.text.isEmpty {
            flash("未能自动回填，请在守护任务中查看未发送草稿。", for: 12)
        }
    }

    var rotationChecks = [UUID: Date]()
    func resetRotation(_ pool: UUID) {
        rotationChecks[pool] = nil
        rotationNotes[pool] = nil
        preparedSpares[pool] = nil
        nextPreparation[pool] = nil
    }
    var notify: ((Notice, Target) -> Void)?
    var pairingService: MacPairingService?
    var pairingUpdates: Task<Void, Never>?
    var remoteOffers: [String: (PhoneGuard, PhoneOffer)] = [:]
    var remoteOfferChannels: [String: ManagedPhoneChannel] = [:]
    let pairingProjection = RelayProjectionCache()
    var didChange: (() -> Void)?
    var pinMenu: (() -> Void)?
    var unpinMenu: (() -> Void)?

    init(demo: Bool = false, snapshot: Bool = false) throws {
        skins = LaunchSkin(demo: demo || snapshot)
        self.demo = demo
        self.snapshot = snapshot
        if demo { panelOpacity = 1 }
        if demo {
            appLease = nil
            bookURL = nil
            journal = try WatchJournal()
        } else {
            pendingWake = true
            let root = try PrivateFiles.directory(PrivateFiles.root)
            appLease = try FileLease(root.appending(path: "app.lock"))
            bookURL = root.appending(path: "workspace.json")
            journal = try WatchJournal(url: root.appending(path: "guard.json"))
            if let bookURL {
                if let active = try PrivateFiles.read(Book.self, from: bookURL) {
                    book = active
                } else if let previous = try PrivateFiles.read(Book.self, from: root.appending(path: "profiles.json")) {
                    try PrivateFiles.store(previous, at: bookURL)
                    book = previous
                }
            }
            // Apply a local cleanup request only after acquiring the workspace lease.
            let cleanup = root.appending(path: "withdraw-cockpit.json")
            if let ids = try PrivateFiles.read(Set<UUID>.self, from: cleanup), let bookURL {
                var draft = book
                draft.withdrawCockpit(ids)
                if draft != book { try PrivateFiles.store(draft, at: bookURL) }
                book = draft
                try FileManager.default.removeItem(at: cleanup)
            }
            for account in observationOrder {
                if let endpoint = Desktop.running(account.id) {
                    window = account.id; windowPoolID = endpoint.poolID; break
                }
            }
            conversations = journal.state.records.values.sorted { $0.granted < $1.granted }.map {
                Conversation(target: $0.target, title: "任务窗口 · " + clock($0.granted), status: $0.status)
            }
        }
    }
    var observationOrder: [Profile] {
        let guarded = Set(guardedCodexAccounts.map(\.id))
        let isolated = book.accounts.filter { $0.source == nil }
        return isolated.filter { guarded.contains($0.id) }
            + isolated.filter { !guarded.contains($0.id) }
    }

    /// Accounts whose isolated Codex processes are part of a pool guard.
    var guardedCodexAccounts: [Profile] {
        let ids = Set(journal.state.guards.values.filter { $0.environment != .daily }.compactMap(\.accountID))
            .union(journal.state.records.values.compactMap { record -> UUID? in
                guard case .isolated(let id) = record.target.environment, record.poolID != nil else { return nil }
                return id
            })
        return book.accounts.filter { ids.contains($0.id) && $0.source == nil }
    }

    var current: Route { routes.last ?? .home }
    var profiles: [Profile] { [daily].compactMap { $0 } + book.accounts }
    func orderedMembers(_ id: UUID, at time: Date? = nil) -> [Profile] {
        let members = book.members(id)
        let candidates = TaskScope.pool(id).ranked(
            from: subscriptionMembers(in: id), compatible: Set(members.map(\.id)), at: time ?? now)
        let usable = Set(candidates.map(\.id))
        return candidates + members.filter { !usable.contains($0.id) }
    }

    var visibleAccounts: [Profile] {
        let candidates =
            unassignedOnly ? book.members(nil) : book.accounts
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return candidates }
        return candidates.filter {
            $0.displayName.localizedCaseInsensitiveContains(query)
                || book.pool($0.poolID)?.name.localizedCaseInsensitiveContains(query) == true
        }
    }
    var attention: Int { conversations.filter { $0.status.needsPerson }.count }
    var canChoose: Bool { !guardCandidates.isEmpty || !localCandidates.isEmpty }
    var indicator: Indicator { .derive(conversations.map(\.status)) }
    var sorted: [Conversation] {
        return conversations.sorted { $0.status.priority < $1.status.priority }
    }

    var guardedPools: [ResourcePool] {
        book.pools.filter { journal.state.guards[$0.id] != nil }
    }

    /// Every currently running LongRun-owned Codex instance. Existing guards
    /// are sorted after available instances so a new guard stays the primary
    /// action. The process identity is the persisted endpoint instance UUID.
    var codexChoices: [CodexEnvironmentChoice] {
        let choices = book.accounts.compactMap { account -> CodexEnvironmentChoice? in
            guard account.source == nil, let endpoint = Desktop.running(account.id) else { return nil }
            let guardEntry = journal.state.guards.values.first { binding in
                if binding.environment != .daily && binding.accountID == account.id { return true }
                guard binding.accountID == nil, binding.environment == .isolated(account.id) else { return false }
                return binding.host == endpoint.instance.uuidString
            }
            let sessions = journal.state.records.values.filter {
                $0.target.environment == .isolated(account.id) && $0.target.host == endpoint.instance.uuidString
            }.count
            return CodexEnvironmentChoice(
                accountID: account.id, endpoint: endpoint, poolID: endpoint.poolID,
                guardedPoolID: guardEntry?.poolID, sessionCount: sessions)
        }
        return choices.sorted { left, right in
            if left.isGuarded != right.isGuarded { return !left.isGuarded }
            let leftName = book.accounts.first(where: { $0.id == left.accountID })?.displayName ?? ""
            let rightName = book.accounts.first(where: { $0.id == right.accountID })?.displayName ?? ""
            return leftName.localizedStandardCompare(rightName) == .orderedAscending
        }
    }

    var availableCodexChoices: [CodexEnvironmentChoice] { codexChoices.filter { !$0.isGuarded } }

    var mainGuard: CodexGuard? {
        journal.state.guards.values.first { $0.environment == .daily }
    }

    func codexChoice(_ id: UUID?) -> CodexEnvironmentChoice? {
        codexChoices.first { $0.id == id }
    }

    func refreshCodexChoices() {
        codexChoiceRevision = UUID()
    }

    func conversations(in pool: UUID) -> [Conversation] {
        conversations.filter { journal.state.records[$0.id]?.poolID == pool }
    }

    func codexStatus(_ pool: ResourcePool) -> GuardStatus {
        if journal.state.guards[pool.id]?.isMonitor == true { return .observing }
        let items = conversations(in: pool.id)
        if items.contains(where: { $0.status.needsPerson }) { return .answer }
        if items.contains(where: {
            switch $0.status {
            case .running, .restored: true
            default: false
            }
        }) { return .running }
        if items.contains(where: { if case .waiting = $0.status { true } else { false } }) { return .waiting(nil) }
        if items.contains(where: { $0.status == .disconnected }) { return .disconnected }
        return .observing
    }

    func manualQuotaReset(_ id: UUID) {
        guard current == .resetQuota(id), busy == nil,
              let profile = book.accounts.first(where: { $0.id == id }),
              profile.source == nil, !profile.needsLogin, (profile.current(at: now)?.resetCredits ?? 0) > 0
        else { return }
        back()
        guard !demo else { flash("演示模式不会消耗重置次数"); return }
        guard online else { failure(CodexIssue.disconnected); return }
        perform("正在重置额度") { [self] in
            let outcome = try await accounts.consumeReset(profile)
            let message = switch outcome {
            case .reset: "额度已重置"
            case .noCredit: "没有可用的重置次数"
            case .nothingToReset: "当前无需重置额度"
            case .alreadyRedeemed: "该重置机会已使用"
            case .uncertain: "重置结果待确认，请先核对额度，避免重复操作"
            }
            do {
                try await readAccount(profile)
                flash(message)
            } catch {
                flash(message + "。最新额度暂不可用", for: 10)
            }
        }
    }

    func select(_ destination: Page, unassigned: Bool = false) {
        guard busy == nil else { return }
        home()
        search = ""
        taskFilter = .all
        accountFilter = .all
        unassignedOnly = unassigned
        page = destination
    }

    func push(_ page: Route) {
        operationMenu = nil
        message = nil
        if case .addMember(let target) = page {
            pendingMoves = []
            moveOrigins = Dictionary(
                uniqueKeysWithValues: book.accounts.filter { $0.poolID != target }.map { ($0.id, $0.poolID) })
        }
        if page == .scope {
            if !guardPools.contains(where: { $0.id == selectedPoolID }) { selectedPoolID = guardPools.first?.id }
        }
        routes.append(page)
        if page == .choose { refreshCodexChoices() }
    }
    func back() {
        message = nil
        if !routes.isEmpty { routes.removeLast() }
    }
    func home() { operationMenu = nil; routes.removeAll(); message = nil }

    func flash(_ text: String, for seconds: Int = 5, undo: Bool = false) {
        showingUndo = undo
        feedback?.cancel()
        message = text
        feedback = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, self?.message == text else { return }
            self?.message = nil
        }
    }

    @discardableResult func commit<T>(_ update: (inout Book) throws -> T) throws -> T {
        var draft = book
        let result = try update(&draft)
        for profile in book.accounts where launchingAccountIDs.contains(profile.id) {
            guard draft.accounts.contains(where: {
                $0.id == profile.id && $0.poolID == profile.poolID && $0.owner == profile.owner
                    && $0.account == profile.account && $0.source == profile.source
            }) else { throw StorageError.busy }
        }
        for binding in journal.state.guards.values {
            guard let pool = draft.pool(binding.poolID), pool.mode == .codex,
                binding.accountID.map({ id in
                    draft.members(pool.id).contains { member in
                        member.id == id && member.account == binding.account &&
                        (member.source == nil || (binding.environment == .daily && binding.isMonitor && member.source == .linkedCodex))
                    }
                }) ?? true
            else {
                throw PoolIssue.apiGuardConflict
            }
        }
        for record in journal.state.records.values {
            if case .isolated(let id) = record.target.environment,
               book.accounts.first(where: { $0.id == id })?.poolID != draft.accounts.first(where: { $0.id == id })?.poolID {
                throw PoolIssue.apiGuardConflict
            }
        }
        if let bookURL, draft != book {
            do {
                try PrivateFiles.store(draft, at: bookURL)
            } catch StorageError.write {
                // Atomic replacement can briefly lose the destination during a
                // concurrent filesystem event. Retry the same bytes once before
                // pausing the operation. No external action happens between writes.
                try PrivateFiles.store(draft, at: bookURL)
            }
        }
        book = draft
        refreshAPIs()
        if let lastMove, !book.canUndo(lastMove) { self.lastMove = nil }
        return result
    }

    func failure(_ error: Error) {
        if error is CancellationError { flash("操作已取消"); return }
        if let issue = error as? PoolIssue { flash(issue.message); return }
        if let issue = error as? CodexIssue { flash(issue.message, for: 10); return }
        if case StorageError.busy = error { flash("专用账号正在使用，请稍后重试。"); return }
        if error is StorageError { flash("无法安全保存记录，已暂停操作。"); return }
        flash("操作未完成，请稍后重试。")
    }

    func perform(_ title: String, _ work: @escaping @MainActor () async throws -> Void) {
        guard busy == nil else { return }
        operationMenu = nil
        message = nil
        busy = title
        operation = Task {
            defer {
                busy = nil
                operation = nil
                if !demo { now = Date() }
                didChange?()
                if pendingWake && online && !demo { Task { await self.tick(force: true) } }
            }
            do { try await work() } catch { failure(error) }
        }
    }

    func addAccount() {
        push(.credentials)
    }

    func requestStop(_ task: Conversation) {
        guard busy == nil, current == .home, conversations.contains(where: { $0.target == task.target }) else { return }
        push(.stopGuard(task.id))
    }

    func requestStopCodex(_ poolID: UUID) {
        guard busy == nil, current == .home, guardedPool(poolID) else { return }
        push(.stopGuard("codex:" + poolID.uuidString))
    }

    func confirmStop(_ id: String) {
        guard busy == nil, current == .stopGuard(id) else { return }
        if let raw = id.split(separator: ":").last, id.hasPrefix("codex:"), let pool = UUID(uuidString: String(raw)) {
            revokeCodex(pool)
            return
        }
        guard let task = conversations.first(where: { $0.id == id }) else { back(); return }
        revoke(task)
    }

    func remove(_ account: Profile) {
        guard !journal.state.guards.values.contains(where: { $0.accountID == account.id }),
            !conversations.contains(where: { $0.target.environment == .isolated(account.id) }) else {
            failure(PoolIssue.apiGuardConflict)
            return
        }
        guard !isOpen(account) else { flash("请先在原版客户端关闭该账号的任务窗口。"); return }
        perform("正在移除专用账号") { [self] in
            guard book.accounts.contains(where: { $0.id == account.id && $0.source == account.source &&
                $0.owner == account.owner && $0.account == account.account }),
                !openingIsolatedIDs.contains(account.id), !isOpen(account) else { throw PoolIssue.outdated }
            let outcome: Accounts.Removal = demo ? .normal : try await accounts.removeFromCatalog(account)
            if !demo { try WebLoginStore.delete(account) }
            try commit { $0.accounts.removeAll { $0.id == account.id } }
            guardCandidates.removeAll { $0.target.environment == .isolated(account.id) }
            pendingMoves.removeAll { $0.accountID == account.id }
            openAccountIDs.remove(account.id)
            if foregroundAccount == account.id { foregroundAccount = nil }
            quotaSchedule.clear(account.id)
            modelUnavailableIDs.remove(account.id)
            home()
            switch outcome {
            case .normal: flash("已移除「" + account.displayName + "」")
            case .local: flash("已移除账号并清理本地授权，未确认远端退出。")
            case .unconfirmed: flash("已从 LongRun 移除账号，部分本地授权可能仍保留，未确认远端退出。", for: 12)
            }
        }
    }

    var guardPools: [ResourcePool] {
        let candidates = freePools.filter { pool in
            !book.members(pool.id).contains { launchingAccountIDs.contains($0.id) }
        }
        if selectedMainCodex {
            if let binding = changingMain, binding == mainGuard, let pool = book.pool(binding.poolID) { return [pool] }
            guard mainGuard == nil else { return [] }
            return book.pools.filter { pool in
                pool.mode == .codex && !activeAPIs.contains(pool.id) && !guardedPool(pool.id)
                    && !mainObservationMembers(in: pool.id).isEmpty
                    && !book.members(pool.id).contains { launchingAccountIDs.contains($0.id) }
            }
        }
        if let selectedCodexID {
            guard let choice = codexChoice(selectedCodexID), !choice.isGuarded,
                let account = book.accounts.first(where: { $0.id == choice.accountID }) else { return [] }
            return candidates.filter { pool in
                account.poolID == pool.id
                    && (choice.endpoint.poolID == nil || choice.endpoint.poolID == pool.id)
                    && (choice.endpoint.environmentID == nil || choice.endpoint.environmentID == pool.environmentID)
            }
        }
        guard let task = pendingGuard, case .isolated(let id) = task.target.environment else { return candidates }
        return candidates.filter { pool in book.members(pool.id).contains { $0.id == id && $0.source == nil } }
    }

    /// Independent Codex guards use accounts that LongRun can launch and
    /// rotate. The read-only account linked to the user's main Codex remains
    /// available for inspection and local sessions.
    func mainObservationMembers(in poolID: UUID) -> [Profile] {
        book.members(poolID).filter { $0.source == nil || $0.source == .linkedCodex }
    }

    func guardMembers(in poolID: UUID) -> [Profile] {
        book.members(poolID).filter { $0.source == nil }
    }

    func subscriptionMembers(in poolID: UUID) -> [Profile] {
        book.pool(poolID)?.mode == .api
            ? TaskScope.pool(poolID).candidates(book.members(poolID))
            : guardMembers(in: poolID)
    }

    func beginGuard(pool: UUID? = nil) {
        guard busy == nil, current == .home else { return }
        pendingGuard = nil
        selectedCodexID = nil
        selectedMainCodex = false
        if let pool, !freePools.contains(where: { $0.id == pool }) {
            flash("该池正在使用或没有账号。")
            return
        }
        selectedPoolID = pool
        if pool == nil {
            push(.choose)
        } else {
            startOrReturn(pool: pool)
        }
    }

    @Published var loadingRecent = false
    @Published var recentError = false
    @Published var recentCursor: String?
    private var recentLoad: Task<Void, Never>?

    func loadRecentGuardCandidates(more: Bool = false) {
        guard !demo, current == .choose, !loadingRecent else { return }
        loadingRecent = true
        recentError = false
        let cursor = more ? recentCursor : nil
        recentLoad = Task { [weak self, accounts] in
            do {
                let (rows, next) = try await accounts.recentThreads(cursor: cursor)
                guard !Task.isCancelled, let self else { return }
                var candidates = more ? localCandidates : []
                var seen = Set((candidates + conversations).map { $0.target.thread })
                for row in rows where seen.insert(row.target.thread).inserted {
                    candidates.append(Conversation(target: row.target, title: row.title, status: .observing,
                                                   project: row.project, recent: row.recent))
                }
                localCandidates = candidates
                recentCursor = next
            } catch {
                guard !Task.isCancelled else { return }
                self?.recentError = true
            }
            self?.loadingRecent = false
            self?.recentLoad = nil
        }
    }

    func startOrReturn(pool: UUID? = nil) {
        pendingGuard = nil
        selectedCodexID = nil
        selectedMainCodex = false
        selectedPoolID = pool
        push(.scope)
    }

    func recoverGuard(_ poolID: UUID) {
        // Entering perform() sets busy, which would invalidate an automatic
        // switch while it is waiting for the desktop or the new login.
        guard rotatingPool == nil else {
            flash("正在切换守护账号，请等待切换完成。")
            return
        }
        guard busy == nil, let binding = journal.state.guards[poolID] else {
            flash("无法恢复这个守护 Codex，请先核对账号和窗口。", for: 8)
            return
        }
        if binding.environment == .daily {
            recoverMainGuard(binding)
            return
        }
        guard case .isolated = binding.environment,
              let accountID = guardAccountID(poolID),
              let profile = guardMembers(in: poolID).first(where: { $0.id == accountID })
        else { flash("无法恢复这个守护 Codex，请先核对账号和窗口。", for: 8); return }
        let epoch = connectionEpoch
        let targets = journal.state.records.values
            .filter { $0.poolID == poolID }
            .map(\.target)
        perform("正在恢复守护 Codex") { [self] in
            if try await recoverLowQuota(binding, source: profile, epoch: epoch) { return }
            if profile.current(at: Date())?.usable(at: Date(), for: profile.account) != true {
                try await readAccount(profile, requireModel: true)
            }
            guard let endpoint = try await guardEndpoint(for: profile, in: poolID, epoch: epoch) else {
                throw CodexIssue.ownership
            }
            let host = endpoint.instance.uuidString
            let migratedTargets = Dictionary(uniqueKeysWithValues: targets.map { target in
                (target.thread, Target(environment: .isolated(profile.id), host: host,
                                       account: profile.account, workspace: target.workspace, thread: target.thread))
            })
            let tracked = Set(migratedTargets.values)
            let threads = try await accounts.observe(profile, receipts: [:], usage: journal.state.usageCursors,
                                                     tracked: tracked)
            guard online, epoch == connectionEpoch else { throw CodexIssue.disconnected }
            if host != binding.host {
                try journal.update {
                    try $0.switchCodex(pool: poolID, accountID: profile.id, account: profile.account,
                                       host: host)
                    try $0.migrateCodexSessions(migratedTargets, pool: poolID)
                }
                conversations = conversations.map { item in
                    guard let target = migratedTargets[item.target.thread] else { return item }
                    return Conversation(target: target, title: item.title, status: .disconnected,
                                        note: item.note, resumed: item.resumed, project: item.project, recent: item.recent)
                }
            }
            try reconcile(threads, account: profile, instance: endpoint.instance)
            window = profile.id
            windowPoolID = poolID
            flash("已恢复守护 Codex")
        }
    }

    private func recoverMainGuard(_ binding: CodexGuard) {
        guard let accountID = binding.accountID,
              let profile = guardMembers(in: binding.poolID).first(where: { $0.id == accountID })
        else {
            flash("无法恢复这个守护 Codex，请先核对账号和窗口。", for: 8)
            return
        }
        let epoch = connectionEpoch
        perform("正在恢复主窗口会话") { [self] in
            while updating { try await Task.sleep(for: .milliseconds(60)) }
            guard online, epoch == connectionEpoch, mainGuard == binding else { throw PoolIssue.outdated }
            if profile.guardLoginExpired,
               await failoverCredentialLoss(profile, pool: binding.poolID, epoch: epoch, manualRecovery: true) {
                return
            }
            if !binding.isMonitor, let endpoint = Desktop.mainEndpoint() {
                let actual: Profile?
                do {
                    actual = try await accounts.recoveredMainMember(guardMembers(in: binding.poolID),
                                                                    replacing: accountID, endpoint: endpoint)
                } catch {
                    if let issue = error as? CodexIssue, issue == .login,
                       await failoverCredentialLoss(profile, pool: binding.poolID, epoch: epoch, manualRecovery: true) {
                        return
                    }
                    throw error
                }
                guard let actual else { return }
                let rows: [LiveThread]
                do {
                    rows = try await accounts.observeMain(actual, guardGranted: binding.granted)
                } catch {
                    if let issue = error as? CodexIssue, issue == .login,
                       await failoverCredentialLoss(actual, pool: binding.poolID, epoch: epoch, manualRecovery: true) {
                        return
                    }
                    throw error
                }
                guard online, epoch == connectionEpoch, mainGuard == binding, Desktop.mainEndpoint() == endpoint,
                      !remoteOperations.contains(binding.poolID), !activeAPIs.contains(binding.poolID),
                      guardMembers(in: binding.poolID).contains(where: {
                          $0.id == actual.id && $0.owner == actual.owner && $0.account == actual.account
                      }) else { throw PoolIssue.outdated }
                try recordMainSwitch(binding, to: actual)
                guard let current = mainGuard else { throw PoolIssue.outdated }
                try reconcile(rows, account: actual, instance: nil, main: current)
                try await refreshUnloadedMain(current, profile: actual, endpoint: endpoint)
                pendingWake = true
                flash("已重新连接 " + actual.displayName + " 的主窗口守护")
                return
            }
            if !binding.isMonitor, try await recoverLowQuota(binding, source: profile, epoch: epoch) { return }
            guard online, epoch == connectionEpoch else { throw CodexIssue.disconnected }
            var draft: MainDraft?
            if Desktop.mainEndpoint() == nil {
                try await readAccount(profile, requireModel: true)
                guard let choice = guardMembers(in: binding.poolID).first(where: { $0.id == profile.id }) else { throw PoolIssue.outdated }
                let expectedApplication = try mainApplicationForLaunch()
                try await accounts.switchMain(to: choice, controlled: true, expected: nil, expectedApplication: expectedApplication,
                    beforeClose: { [self] in
                        draft = Desktop.captureDraft(endpoint: nil, threads: [], manualMain: true)
                        retainDraft(draft)
                    }, validate: { [self] in
                        guard online, connectionEpoch == epoch, mainGuard == binding,
                              !remoteOperations.contains(binding.poolID) else { throw PoolIssue.outdated }
                    })
            }
            guard let renderer = Desktop.mainEndpoint() else { throw CodexIssue.mainControl }
            let threads = try await accounts.observeMain(profile, usage: journal.state.usageCursors, guardGranted: binding.granted)
            guard online, epoch == connectionEpoch, mainGuard == binding, Desktop.mainEndpoint() == renderer else {
                throw CodexIssue.ownership
            }
            if binding.isMonitor {
                try journal.update { try $0.switchCodex(pool: binding.poolID, accountID: profile.id,
                    account: profile.account, host: binding.host, enableControl: true) }
            }
            guard let current = mainGuard else { throw PoolIssue.outdated }
            try reconcile(threads, account: profile, instance: nil, main: current)
            try await refreshUnloadedMain(current, profile: profile, endpoint: renderer)
            resetRotation(binding.poolID)
            pendingWake = true
            flash("已恢复主窗口守护")
            await returnToDraft(draft, destination: renderer)
        }
    }

    func refreshUnloadedMain(_ binding: CodexGuard, profile: Profile, endpoint: Endpoint) async throws {
        guard journal.state.records.values.contains(where: {
            $0.poolID == binding.poolID && $0.status == .disconnected
        }) else { return }
        let epoch = connectionEpoch
        let loaded = try await accounts.loadedMainIDs(profile, endpoint: endpoint)
        guard online, epoch == connectionEpoch, Desktop.mainEndpoint() == endpoint else { throw PoolIssue.outdated }
        try journal.update { try $0.confirmUnloaded(in: binding, loaded: loaded) }
    }

    func selectCodex(_ choice: CodexEnvironmentChoice) {
        guard !choice.isGuarded, availableCodexChoices.contains(where: { $0.id == choice.id }) else { return }
        selectedCodexID = choice.id
        selectedMainCodex = false
        pendingGuard = nil
        selectedPoolID = nil
        push(.scope)
    }

    func selectMainCodex() {
        guard mainGuard == nil else { return }
        changingMain = nil
        mainTurns = []
        selectedTurns = []
        mainTurnHint = nil
        detectedMainPool = nil
        selectedCodexID = nil
        selectedMainCodex = true
        pendingGuard = nil
        selectedPoolID = nil
        push(.scope)
        mainCandidate = nil
        if !demo { refreshMainTurns() }
    }

    func addNewCodexGuard() {
        selectedCodexID = nil
        selectedMainCodex = false
        pendingGuard = nil
        selectedPoolID = nil
        push(.scope)
    }

    func selectGuard(_ task: Conversation) {
        guard (guardCandidates + localCandidates).contains(where: { $0.target == task.target }) else { return }
        pendingGuard = task
        selectedPoolID = nil
        push(.scope)
    }

    func bindGuard(_ task: Conversation, pool: UUID, verified: Target? = nil) throws {
        guard (guardCandidates + localCandidates).contains(where: { $0.target == task.target }),
              (guardPools.contains(where: { $0.id == pool }) || journal.state.guards[pool] != nil),
              !conversations.contains(where: { $0.id == task.id }) else { throw PoolIssue.apiGuardConflict }
        if case .isolated(let id) = task.target.environment {
            guard (demo || window == id), book.members(pool).contains(where: { $0.id == id }) else { throw PoolIssue.unknown }
            if !demo, Desktop.running(id)?.instance.uuidString != task.target.host { throw CodexIssue.ownership }
        } else if !demo && verified != task.target { throw CodexIssue.ownership }
        try journal.update {
            if $0.guards[pool] == nil {
                try $0.bindCodex(
                    pool: pool, environmentID: book.pool(pool)?.environmentID, environment: task.target.environment, host: task.target.host,
                    account: task.target.account, accountID: nil, at: grantTime)
            }
            try $0.attach(task.target, to: pool, at: grantTime)
        }
        conversations.append(task)
        guardCandidates.removeAll { $0.id == task.id }
        localCandidates = []
        pendingGuard = nil
        home()
        didChange?()
    }

    func bindCodex(pool: UUID, account: Profile, endpoint: Endpoint, at time: Date? = nil) throws {
        let checkedAt = time ?? Date()
        guard guardPools.contains(where: { $0.id == pool }),
            let member = guardMembers(in: pool).first(where: { $0.id == account.id }),
            member.account == account.account, member.owner == account.owner,
            member.current(at: checkedAt)?.usable(at: checkedAt, for: account.account) == true
        else { throw PoolIssue.unavailableAccounts }
        guard Desktop.running(account.id) == endpoint, endpoint.belongs(to: book.pool(pool)) else {
            throw CodexIssue.ownership
        }
        try journal.update {
            try $0.bindCodex(
                pool: pool, environmentID: book.pool(pool)?.environmentID, environment: .isolated(account.id),
                host: endpoint.instance.uuidString,
                account: account.account, accountID: account.id, at: time ?? grantTime)
        }
        resetRotation(pool)
        selectedPoolID = nil
        selectedCodexID = nil
        selectedMainCodex = false
        pendingGuard = nil
        home()
        didChange?()
    }

    func launch() {
        if selectingUnguardedTurns {
            guard let choice = book.accounts.first(where: { $0.id == mainCandidate }) else { return }
            switchMainManually(choice)
            return
        }
        guard current == .scope, busy == nil, let targetPool = selectedPoolID,
              guardPools.contains(where: { $0.id == targetPool }) else {
            flash("请选择有账号的空闲资源池。")
            return
        }
        let adoptingMainCodex = selectedMainCodex
        let selected = selectedCodexID.flatMap { codexChoice($0) }
        if selectedCodexID != nil && selected == nil {
            flash("该 Codex 环境已不可用，请刷新列表。")
            return
        }
        if let pendingGuard {
            if !demo && pendingGuard.target.environment == .daily {
                perform("正在核对会话") { [self] in
                    let (rows, _) = try await accounts.recentThreads(watching: [pendingGuard.target])
                    guard current == .scope, self.pendingGuard?.target == pendingGuard.target,
                          selectedPoolID == targetPool, let row = rows.first, row.target == pendingGuard.target
                    else { throw CodexIssue.ownership }
                    try bindGuard(pendingGuard, pool: targetPool, verified: row.target)
                    applyLocal(rows, targets: [row.target])
                }
                return
            }
            do { try bindGuard(pendingGuard, pool: targetPool) } catch { failure(error) }
            return
        }
        perform("正在核对账号和模型") { [self] in
            // Let the in-flight background read finish before requesting a model check.
            while updating { try await Task.sleep(for: .milliseconds(50)) }
            let epoch = connectionEpoch
            if adoptingMainCodex && !demo && changingMain == nil {
                if try await beginMainObservation(pool: targetPool, epoch: epoch) { return }
                guard !guardMembers(in: targetPool).isEmpty else { throw CodexIssue.localLogin }
            }
            var candidates = try await verifiedGuardCandidates(in: targetPool, preferred: adoptingMainCodex ? mainCandidate : selected?.accountID)
            if adoptingMainCodex, let binding = changingMain {
                guard binding == mainGuard else { throw PoolIssue.outdated }
                candidates.removeAll { $0.id == binding.accountID || (mainCandidate != nil && $0.id != mainCandidate) }
            }
            guard current == .scope, selectedPoolID == targetPool, selectedCodexID == selected?.id,
                guardPools.contains(where: { $0.id == targetPool }),
                selectedMainCodex == adoptingMainCodex,
                selected.map({ Desktop.running($0.accountID) == $0.endpoint }) ?? true
            else { throw CodexIssue.ownership }
            if adoptingMainCodex && !demo {
                try await startMainGuard(candidates, pool: targetPool, epoch: epoch)
                return
            }
            for choice in candidates {
                try Task.checkCancellation()
                guard online, epoch == connectionEpoch else { throw CodexIssue.disconnected }
                if demo {
                    try demoWindow(choice, pool: targetPool)
                    home()
                    page = .tasks
                    return
                }

                if let selected, selected.accountID != choice.id { throw PoolIssue.unavailableAccounts }
                guard let endpoint = try await guardEndpoint(for: choice, in: targetPool, epoch: epoch) else { continue }
                try Task.checkCancellation()
                guard online, epoch == connectionEpoch, current == .scope, selectedPoolID == targetPool,
                    selected.map({ Desktop.running($0.accountID) == endpoint }) ?? true
                else { throw CodexIssue.ownership }
                try bindCodex(pool: targetPool, account: choice, endpoint: endpoint)
                foregroundAccount = choice.id
                window = choice.id
                windowPoolID = targetPool
                page = .tasks
                if let selected, selected.accountID != choice.id {
                    flash("原账号不可用，已使用同池账号 " + choice.displayName)
                }
                return
            }
            throw PoolIssue.unavailableAccounts
        }
    }

    /// Re-read members after each batch. A window or old snapshot is not proof of eligibility.
    func guardOrder(in pool: UUID, verified: Set<UUID>, preferred: UUID?, at time: Date) -> [Profile] {
        var ranked = TaskScope.pool(pool).ranked(
            from: guardMembers(in: pool), compatible: verified, at: time)
        if let preferred, let index = ranked.firstIndex(where: { $0.id == preferred }), index != 0 {
            let selected = ranked.remove(at: index)
            ranked.insert(selected, at: 0)
        }
        return ranked
    }

    func verifiedGuardCandidates(in pool: UUID, preferred: UUID? = nil, replacing: UUID? = nil, manualRecovery: Bool = false) async throws -> [Profile] {
        let epoch = connectionEpoch
        var verified = Set<UUID>()
        var members = guardMembers(in: pool)
        if let replacing {
            let active = members.first { $0.id == replacing }
            let time = demo ? now : Date()
            members.removeAll { $0.account == active?.account || $0.id == mainGuard?.accountID }
            members.sort { ($0.current(at: time)?.limiting?.remaining ?? -1) > ($1.current(at: time)?.limiting?.remaining ?? -1) }
        }
        for member in members where !member.needsLogin && member.id != replacing {
            try Task.checkCancellation()
            guard online, epoch == connectionEpoch else { throw CodexIssue.disconnected }
            if !demo {
                if let endpoint = Desktop.running(member.id), replacing != nil || !endpoint.belongs(to: book.pool(pool)) {
                    continue
                }
                if replacing != nil && !manualRecovery && busy != nil { throw StorageError.busy }
                do { try await readAccount(member, requireModel: true) }
                catch StorageError.busy { continue }
                catch let issue as CodexIssue where issue != .unsupported && issue != .missing {
                    guard online, epoch == connectionEpoch else { throw CodexIssue.disconnected }
                    continue
                }
                catch is DecodingError { continue }
                catch is URLError { continue }
            }
            if replacing != nil {
                let time = demo ? now : Date()
                guard let latest = guardMembers(in: pool).first(where: { $0.id == member.id }),
                      let reading = latest.current(at: time), !reading.lowForGuard,
                      reading.usable(at: time, for: latest.account) else { continue }
                return [latest]
            }
            verified.insert(member.id)
        }
        return guardOrder(in: pool, verified: verified, preferred: preferred, at: demo ? now : Date())
    }

    func guardEndpoint(for choice: Profile, in pool: UUID, epoch: UUID, allowExisting: Bool = true) async throws -> Endpoint? {
        let time = Date()
        guard let candidate = guardMembers(in: pool).first(where: { $0.id == choice.id }),
            candidate.account == choice.account, candidate.owner == choice.owner,
            candidate.current(at: time)?.usable(at: time, for: choice.account) == true
        else { return nil }
        if let existing = Desktop.running(choice.id) {
            guard allowExisting, existing.belongs(to: book.pool(pool)) else { return nil }
            if existing.isNative {
                guard existing.environmentID == book.pool(pool)?.environmentID else { throw CodexIssue.instanceBusy }
                try confirmIsolatedRestart(name: choice.displayName)
                var draft: MainDraft?
                let destination = try await accounts.openInstance(choice, poolID: pool, environment: existing.environmentID,
                    background: false, managed: true, replacing: (choice.id, existing), expectedSource: choice,
                    beforeClose: { [self] in
                        draft = Desktop.captureDraft(endpoint: existing, threads: [], manualAccount: choice.id)
                        retainDraft(draft)
                    }, validate: { [self] in
                        guard online, connectionEpoch == epoch, book.pool(pool)?.environmentID == existing.environmentID,
                              guardMembers(in: pool).contains(where: { $0.id == choice.id }) else { throw PoolIssue.outdated }
                    })
                await returnToDraft(draft, destination: destination, account: choice.id)
                return destination
            }
            return existing
        }
        do {
            return try await openIsolatedWindow(candidate, background: !allowExisting, managed: true)
        } catch let issue as CodexIssue where [.login, .identity, .model, .quota].contains(issue) {
            // The host checks again before creating a window. Only a definitive
            // pre-launch rejection allows trying the next account.
            try recordReadFailure(issue, for: choice, epoch: epoch, at: Date())
            return nil
        }
    }

    func revoke(_ task: Conversation) {
        do {
            try journal.update { $0.revoke(task.target) }
            conversations.removeAll { $0.id == task.id }
            if demo { guardCandidates.append(task) }
            if current == .task(task.id) || current == .stopGuard(task.id) { back() }
            didChange?()
        } catch { failure(error) }
    }

    func revokeCodex(_ poolID: UUID) {
        let accountID = journal.state.guards[poolID]?.environment == .daily ? nil : guardAccountID(poolID)
        if demo {
            do {
                try journal.update { $0.revokeCodex(poolID) }
                resetRotation(poolID)
                if let accountID { openAccountIDs.remove(accountID) }
                if foregroundAccount == accountID { foregroundAccount = nil }
                conversations.removeAll { journal.state.records[$0.id] == nil }
                if current == .stopGuard("codex:" + poolID.uuidString) { back() }
                didChange?()
            } catch { failure(error) }
            return
        }
        perform("正在停止守护 Codex") { [self] in
            try journal.update { $0.revokeCodex(poolID) }
            resetRotation(poolID)
            conversations.removeAll { journal.state.records[$0.id] == nil }
            if window == accountID {
                window = nil
                windowPoolID = nil
            }
            if current == .stopGuard("codex:" + poolID.uuidString) { back() }
            didChange?()
        }
    }

    func visit(_ task: Conversation) {
        if demo || task.target.environment == .daily { push(.task(task.id)); return }
        guard case .isolated(let id) = task.target.environment,
            Desktop.running(id)?.instance.uuidString == task.target.host
        else {
            flash("无法确认原窗口，已保持暂停。"); return
        }
        do { try Desktop.activate(id) } catch { failure(error) }
    }

    func clock(_ date: Date, week: Bool = true, relativeTo reference: Date? = nil) -> String {
        let now = reference ?? self.now
        let calendar = Calendar.current
        let hm = String(
            format: "%02d:%02d", calendar.component(.hour, from: date), calendar.component(.minute, from: date))
        if !week || calendar.isDate(date, inSameDayAs: now) { return hm }
        if calendar.isDate(date, inSameDayAs: calendar.date(byAdding: .day, value: 1, to: now) ?? now) {
            return "明天 " + hm
        }
        return "周" + ["日", "一", "二", "三", "四", "五", "六"][calendar.component(.weekday, from: date) - 1] + " " + hm
    }
}

extension Endpoint {
    func belongs(to pool: ResourcePool?) -> Bool {
        guard let pool, pool.mode == .codex else { return false }
        return (poolID == nil || poolID == pool.id) && (environmentID == nil || environmentID == pool.environmentID)
    }
}

import SwiftUI
import LongRunCore
import LongRunAPI

enum AccountFilter: String, CaseIterable {
    case all = "全部账号", usable = "可用", blocked = "暂不可用", unknown = "待确认"
}

extension PanelModel {
    var poolAccounts: [Profile] {
        visibleAccounts.filter { profile in
            guard accountFilter != .all else { return true }
            if profile.needsLogin || (profile.source == .linkedCodex && book.pool(profile.poolID)?.mode != .api) {
                return accountFilter == .blocked
            }
            guard let reading = profile.current(at: now), reading.allowed != nil else {
                return accountFilter == .unknown
            }
            return reading.usable(at: now, for: profile.account) ? accountFilter == .usable : accountFilter == .blocked
        }
    }
}

struct PoolPage: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                SearchBox(model: model, placeholder: "搜索资源池或账号")
                FilterMenu(model: model, target: .accounts)
                Pill(model.motion.target == .newButton ? "松手建池" : "新建资源池", "plus", .primary) {
                    model.newPool()
                }.accessibilityIdentifier("pools.new").accountTarget(.newButton).longTip("新建资源池  ⌘N")
            }.padding(.top, 42).padding(.bottom, 18)
            GeometryReader { proxy in
                let width = proxy.size.width
                let pools = model.book.pools
                let fit = min(max(1, pools.count), max(2, Int((width + 12) / 280)))
                let size = CGSize(width: width, height: proxy.size.height - 8)
                let laneWidth = max(236, (width + 12) / CGFloat(fit) - 12)
                let visible = model.poolAccounts
                let ids = Set(visible.map(\.id))
                let filtered =
                    model.accountFilter != .all || !model.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ScrollViewReader { reader in
                    VStack(spacing: 0) {
                        HStack(spacing: 16) {
                            if pools.isEmpty {
                                createLane
                            } else {
                                ScrollView(.horizontal) {
                                    HStack(spacing: 12) {
                                        ForEach(pools) { pool in
                                            let ordered = model.orderedMembers(pool.id).filter { ids.contains($0.id) }
                                            AccountLane(model: model, pool: pool, accounts: ordered, filtered: filtered)
                                                .frame(width: laneWidth, height: size.height).id(pool.id)
                                        }
                                    }
                                }.scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                                    .background {
                                        if pools.count > fit {
                                            EdgeScroll(motion: model.motion) { direction in
                                                step(direction, reader: reader, width: laneWidth)
                                            }
                                        }
                                    }
                            }
                        }.frame(width: size.width, height: size.height, alignment: .leading)
                            .task(id: model.spotlight) {
                                guard let id = model.spotlight else { return }
                                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                                withAnimation(reduceMotion || model.snapshot ? nil : .easeInOut(duration: 0.24)) {
                                    reader.scrollTo(id, anchor: .trailing)
                                }
                                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                                if model.spotlight == id {
                                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) {
                                        model.spotlight = nil
                                    }
                                }
                            }
                    }
                }
            }
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private func step(_ direction: Int, reader: ScrollViewProxy, width: CGFloat) {
        let pools = model.book.pools
        let shown = pools.indices.filter {
            guard let rect = model.motion.frames[.lane(pools[$0].id)] else { return false }
            return !rect.isNull && rect.width >= width * 0.6
        }
        guard let index = direction > 0 ? shown.last : shown.first else { return }
        let next = index + direction
        guard pools.indices.contains(next) else { return }
        withAnimation(reduceMotion || model.snapshot ? nil : .easeInOut(duration: 0.18)) {
            reader.scrollTo(pools[next].id, anchor: direction > 0 ? .trailing : .leading)
        }
    }

    private var createLane: some View {
        let over = model.motion.target == .newLane
        return ZStack {
            EmptyBlock(icon: "stack-2", title: over ? "松手建池" : "暂无资源池")
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(over ? Color.ink.opacity(0.07) : Color.sidebar, in: RoundedRectangle(cornerRadius: 23))
            .overlay {
                if over { DragInteractionBeam(cornerRadius: 23) }
            }
            .accountTarget(.newLane)
    }
}

/// Only scroll after a deliberate pause at the edge of the pool viewport.
/// The unassigned column and its vertical scroll position remain fixed.
private struct EdgeScroll: View {
    let motion: AccountMotion
    var step: (Int) -> Void

    private func direction(in rect: CGRect) -> Int {
        guard motion.item != nil, rect.contains(motion.location) else { return 0 }
        if motion.location.x <= rect.minX + 25 { return -1 }
        if motion.location.x >= rect.maxX - 25 { return 1 }
        return 0
    }

    var body: some View {
        GeometryReader { proxy in
            let direction = direction(in: proxy.frame(in: .named("accountWorkspace")))
            Color.clear.task(id: direction) {
                guard direction != 0 else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(480)) } catch { return }
                    step(direction)
                }
            }
        }.allowsHitTesting(false)
    }
}

struct AccountLane: View {
    @ObservedObject var model: PanelModel
    let pool: ResourcePool?
    let accounts: [Profile]
    let filtered: Bool
    private var targeted: Bool { model.motion.target == .lane(pool?.id) }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.longRunContrast) private var contrast

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 7) {
                if let pool {
                    HStack(spacing: 7) {
                        Grip()
                        Icon("stack-2", 18).foregroundStyle(Color.ink)
                        model.searchText(pool.name).lineLimit(1)
                        count
                        Spacer(minLength: 1)
                    }.contentShape(Rectangle())
                        .movable(.pool(pool.id), in: model) {}
                        .accessibilityActions {
                            if model.page == .pools, let i = model.book.pools.firstIndex(where: { $0.id == pool.id }) {
                                if i > 0 {
                                    Button("向左移动") { model.movePool(pool.id, to: model.book.pools[i - 1].id) }
                                }
                                if i + 1 < model.book.pools.count {
                                    Button("向右移动") { model.movePool(pool.id, to: model.book.pools[i + 1].id) }
                                }
                            }
                        }
                        .longTip(pool.name)
                    RoundButton(icon: "plus", label: "移入账号") { model.push(.addMember(pool.id)) }
                    OperationButton(model: model, target: .pool(pool.id), name: pool.name)
                } else {
                    Icon("user-circle", 19).foregroundStyle(Color.brand)
                    Text("未分配").lineLimit(1)
                    count
                    Spacer()
                }
            }.font(.heading(17)).padding(.horizontal, 8).frame(height: 40)
            if let pool {
                PoolReading(model: model, pool: pool)
                    .padding(.horizontal, 10).padding(.bottom, 5)
                    .accessibilityIdentifier("pool.quota." + pool.id.uuidString)
            }
            ScrollView {
                LazyVStack(spacing: 9) {
                    ForEach(accounts) { profile in
                        PoolAccountCard(model: model, profile: profile)
                    }
                    if accounts.isEmpty {
                        VStack(spacing: 12) {
                            Icon("user-plus", 22)
                            Text(filtered ? "没有匹配的账号" : pool == nil ? "暂无未分配账号" : "暂无账号")
                        }.foregroundStyle(Color.muted).frame(maxWidth: .infinity, minHeight: 160)
                    }
                }.padding(.top, 2).padding(.bottom, 10)
            }.scrollBounceBehavior(.basedOnSize)
            if let pool {
                let active = model.activeAPIs.contains(pool.id)
                let apiMode = active || pool.mode == .api
                let bound = model.guardedPool(pool.id)
                if active {
                    APIConnection(model: model, id: pool.id)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                HStack(spacing: 8) {
                    if bound {
                        GuardingPoolLabel(model: model, poolID: pool.id)
                    } else {
                        Text(model.status(pool)).foregroundStyle(Color.muted)
                    }
                    Spacer()
                    Toggle("API 模式", isOn: Binding(get: { apiMode }, set: { _ in model.toggleAPI(pool.id) }))
                        .toggleStyle(.switch).controlSize(.small).tint(Color.ink)
                        .disabled(!active && (bound || model.book.members(pool.id).isEmpty))
                        .accessibilityIdentifier("api.toggle")
                }.font(.label(12)).padding(.horizontal, 9).frame(height: 32)
            }
        }.animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: pool.map { model.activeAPIs.contains($0.id) })
            .padding(8).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background {
                if pool == nil {
                    Color.sidebar
                    Ribbon().frame(height: 114).opacity(0.14).frame(maxHeight: .infinity, alignment: .bottom)
                } else {
                    Color.sidebar
                }
            }.clipShape(RoundedRectangle(cornerRadius: 23, style: .continuous))
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 23)
                        .fill(Color.ink.opacity(0.07))
                        .strokeBorder(Color.ink.opacity(0.72), style: StrokeStyle(lineWidth: 1.2, dash: [6, 5]))
                        .shadow(color: Color.ink.opacity(0.32), radius: 9)
                        .overlay { DragInteractionBeam(cornerRadius: 23) }
                        .overlay(alignment: .top) {
                            Text(dropText).lineLimit(2).multilineTextAlignment(.center)
                                .padding(.horizontal, 13).padding(.vertical, 8).foregroundStyle(Color.inverse)
                                .background(Color.ink.opacity(0.86), in: Capsule()).padding(10)
                        }.allowsHitTesting(false)
                } else if let pool, model.spotlight == pool.id {
                    RoundedRectangle(cornerRadius: 23).strokeBorder(Color.brand, lineWidth: 2).allowsHitTesting(false)
                } else if contrast {
                    RoundedRectangle(cornerRadius: 23).strokeBorder(Color.ink.opacity(0.5)).allowsHitTesting(false)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: targeted)
            .accountTarget(.lane(pool?.id))
            .accessibilityIdentifier("pool.lane." + (pool?.id.uuidString ?? "unassigned"))
    }

    private var count: some View { LaneCount(count: accounts.count, color: pool == nil ? .brand : .ink) }
    private var dropText: String {
        if case .pool = model.motion.item { return "松手移到此列" }
        return pool.map { "松手加入「" + $0.name + "」" } ?? "松手移到未分配"
    }
}

private struct GuardingPoolLabel: View {
    @ObservedObject var model: PanelModel
    let poolID: UUID
    @State private var rotating = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 5) {
            Circle().trim(from: 0.08, to: 0.78).stroke(Color.brand, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                .frame(width: 11, height: 11).rotationEffect(.degrees(rotating ? 360 : 0))
                .animation(reduceMotion ? nil : .linear(duration: 1.1).repeatForever(autoreverses: false), value: rotating)
            Text("守护 Codex").foregroundStyle(Color.muted)
        }.longTip(["守护 Codex", model.guardSessionNames(for: poolID)].compactMap { $0 }.joined(separator: " · "))
            .onAppear { rotating = !reduceMotion }
    }
}

struct PoolAccountCard: View {
    @Environment(\.shortWindow) private var shortWindow
    @ObservedObject var model: PanelModel
    let profile: Profile
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder private var accountName: some View {
        let name = profile.displayName
        if let separator = name.lastIndex(of: "@"), separator > name.startIndex {
            ViewThatFits(in: .horizontal) {
                model.searchText(name).font(.heading(15)).fixedSize()
                VStack(alignment: .leading, spacing: 1) {
                    model.searchText(String(name[..<separator])).font(.heading(14))
                    model.searchText(String(name[separator...])).font(.label(12)).foregroundStyle(Color.muted)
                }.lineLimit(1).minimumScaleFactor(0.9).truncationMode(.middle)
            }.accessibilityElement(children: .ignore).accessibilityLabel(name).longTip(name)
        } else {
            model.searchText(name).font(.heading(15)).lineLimit(1).truncationMode(.middle).longTip(name)
        }
    }

    var body: some View {
        face(background: .surface)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.openAccount(profile) }
            .shadow(color: .black.opacity(hovered ? 0.08 : 0), radius: 6, y: 3)
            .onHover { hovered = $0 }
            .offset(y: hovered && !reduceMotion ? -2 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hovered)
            .movableAccount(profile, in: model) { model.openAccount(profile) }
            .accessibilityAction(named: "移回未分配") {
                if profile.poolID != nil { model.move(profile.id, to: nil) }
            }
    }

    func face(background: Color) -> some View {
        let quotas = model.accountQuota(profile)
        return VStack(alignment: .leading, spacing: shortWindow ? 8 : 14) {
            HStack(spacing: 9) {
                Avatar(profile: profile, size: shortWindow ? 34 : 39,
                    refreshing: model.refreshingQuotaIDs.contains(profile.id), snapshot: model.snapshot)
                VStack(alignment: .leading, spacing: 4) {
                    accountName
                    Text(model.accountStatus(profile)).font(.system(size: 12)).foregroundStyle(
                        profile.needsLogin ? Color.danger : Color.muted)
                }.frame(maxWidth: .infinity, alignment: .leading)
                Grip()
            }
            if !quotas.isEmpty {
                AccountQuotaMeters(windows: quotas, animate: !model.snapshot, showsDetails: false)
            }
        }.padding(shortWindow ? 12 : 15).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(Surface(fill: background))
            .contentShape(RoundedRectangle(cornerRadius: 18))
    }
}

private struct APIConnection: View {
    @ObservedObject var model: PanelModel
    let id: UUID

    var body: some View {
        let address = model.services[id]?.address ?? (model.snapshot ? "http://127.0.0.1:54321/v1" : "正在连接")
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Responses API").font(.display(14))
                Spacer()
                Button("重置密钥") { model.push(.resetKey(id)) }
                    .buttonStyle(.plain).font(.label(12)).foregroundStyle(Color.muted).operationTip(.resetKey)
            }
            Text(address).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                .minimumScaleFactor(0.8).textSelection(.enabled)
            HStack(spacing: 8) {
                copyButton("复制地址", secret: false)
                copyButton("复制密钥", secret: true)
            }
        }.padding(12).modifier(Surface()).fixedSize(horizontal: false, vertical: true)
    }

    private func copyButton(_ label: String, secret: Bool) -> some View {
        Button { model.copy(secret, in: id) } label: {
            HStack(spacing: 5) {
                Icon(secret ? "key" : "copy", 14)
                Text(label).font(.label(12))
            }.frame(maxWidth: .infinity, minHeight: 29).background(Color.subtle, in: Capsule())
        }.buttonStyle(.plain).operationTip(secret ? .copyKey : .copyAddress)
    }
}

import SwiftUI

struct Accounts: View {
    @Environment(MobileStore.self) private var store
    private struct SwitchRequest: Identifiable {
        let id = UUID()
        let device: DeviceState
        let account: CatalogAccount
    }
    @State private var switchRequest: SwitchRequest?
    @State private var dragKey = UUID()
    @State private var query = ""
    @State private var filter: AccountListFilter = .all
    let now: Date

    var body: some View {
        LazyVStack(spacing: 11) {
            if let device = store.selected {
                DeviceStatus(device: device, now: now)
                if !device.binding.scopes.contains(.accounts) {
                    EmptyNote(icon: "lock", title: "此 Mac 未授权查看账号")
                } else if let snapshot = device.snapshot {
                    AccountSearch(query: $query, filter: $filter)
                    if snapshot.accounts.isEmpty { EmptyNote(icon: "person.crop.circle", title: "暂无账号") }
                    ForEach(snapshot.accounts.filter { matches($0, snapshot: snapshot) }) { account in
                        let card = accountCard(
                            account, snapshot: snapshot, device: device,
                            showPool: device.binding.scopes.contains(.pools))
                        if device.canEditAccounts(at: now), snapshot.supportsReorder == true {
                            let prefix = "\(dragKey)-\(device.id)-\(device.generation)-\(snapshot.catalogVersion ?? 0)-"
                            card.draggable(prefix + account.id)
                            .dropDestination(for: String.self) { ids, _ in
                                guard ids.count == 1, let source = ids.first, source.hasPrefix(prefix),
                                    let from = snapshot.accounts.firstIndex(where: { prefix + $0.id == source }),
                                    let to = snapshot.accounts.firstIndex(where: { $0.id == account.id }), from != to
                                else { return false }
                                var reordered = snapshot.accounts
                                let item = reordered.remove(at: from)
                                reordered.insert(item, at: min(to, reordered.count))
                                Task {
                                    do { try await store.reorderAccounts(reordered, device: device) }
                                    catch { store.alert = error.localizedDescription }
                                }
                                return true
                            }
                        } else { card }
                    }
                } else {
                    EmptyNote(icon: "arrow.triangle.2.circlepath", title: "等待 Mac 同步")
                }
            }
        }.screenScroll().id(store.selectedId)
            .onChange(of: store.selectedId) { _, _ in switchRequest = nil }
            .alert(item: $switchRequest) { request in
                Alert(title: Text("切换 Codex 主窗口账号？"),
                      message: Text("将在「\(request.device.name)」空闲时重开主窗口，默认登录改为「\(request.account.displayName)」。共用登录的命令行也会受影响。不会发送消息。"),
                      primaryButton: .cancel(Text("取消")),
                      secondaryButton: .default(Text("确认切换")) {
                          guard store.selectedId == request.device.id else { return }
                          update(request.account, device: request.device, action: .switchMain)
                      })
            }
    }

    private func matches(_ account: CatalogAccount, snapshot: DeviceSnapshot) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let pool = snapshot.pools.first { $0.id == account.poolId }?.name ?? "未分配"
        let found = text.isEmpty || account.displayName.localizedCaseInsensitiveContains(text)
            || account.planType.localizedCaseInsensitiveContains(text) || pool.localizedCaseInsensitiveContains(text)
        let state = filter.matches(account, pool: pool)
        return found && state
    }

    private func accountCard(
        _ account: CatalogAccount, snapshot: DeviceSnapshot, device: DeviceState,
        showPool: Bool
    ) -> some View {
        let pool = snapshot.pools.first { $0.id == account.poolId }?.name ?? "未分配"
        let linked = account.localAuthorization == .verified
        let online = device.ready(at: now)
        return VStack(spacing: 12) {
            HStack(spacing: 11) {
                MobileHarnessIcon(harness: account.harness)
                VStack(alignment: .leading, spacing: 4) {
                    Text(account.displayName).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 6) {
                        MobilePlanBadge(account.planType)
                        if account.isMainAccount == true {
                            Text("主窗口").font(.caption2.weight(.medium)).foregroundStyle(Color.muted)
                        }
                        if let until = account.subscriptionUntil {
                            Text(subscriptionRemaining(until)).font(.caption2).foregroundStyle(Color.muted)
                        }
                        if showPool { Text(pool).font(.caption).foregroundStyle(Color.muted).lineLimit(1) }
                    }
                    if !linked {
                        Text(account.localAuthorization == .required ? "需在此 Mac 登录" : "登录状态待核实")
                            .font(.caption.weight(.medium)).foregroundStyle(Color.caution)
                    }
                }
                Spacer(minLength: 0)
                if device.pendingAccount?.accountId == account.id {
                    ProgressView().controlSize(.small)
                } else if device.canEditAccounts(at: now) {
                    Menu {
                        if account.canSwitchMain == true, device.binding.scopes.contains(.controls) {
                            Button("切换主窗口账号", systemImage: "arrow.left.arrow.right") {
                                switchRequest = SwitchRequest(device: device, account: account)
                            }
                        }
                        if account.canRefresh == true {
                            Button("刷新额度", systemImage: "arrow.clockwise") {
                                update(account, device: device, action: .refresh)
                            }
                        }
                        if device.canEditPools(at: now) {
                            Section("移至资源池") {
                                ForEach(snapshot.pools.filter { $0.id != account.poolId }) { option in
                                    Button {
                                        update(account, device: device, action: .move, poolId: option.id)
                                    } label: {
                                        Label(option.name, systemImage: "square.stack.3d.up")
                                    }
                                }
                                if account.poolId != nil {
                                    Button("移出资源池", systemImage: "minus.circle") {
                                        update(account, device: device, action: .move)
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.title3).foregroundStyle(Color.muted)
                            .frame(width: 44, height: 44)
                    }.accessibilityLabel("管理账号").accessibilityIdentifier("account.manage." + account.id)
                } else {
                    StatusDot(color: online && linked ? .positive : .quiet).padding(.trailing, 3)
                }
            }
            if account.planType != "API Key" {
                if account.weeklyOnly == true || account.fiveHour != nil || account.weekly != nil {
                    VStack(alignment: .leading, spacing: 10) {
                        if account.showsShort {
                            window("5 小时", remaining: account.fiveHour, reset: account.fiveHourReset, live: online && linked)
                        }
                        window("周额度", remaining: account.weekly, reset: account.weeklyReset, live: online && linked)
                        if let checked = account.quotaCheckedAt, !linked || !online {
                            Text("上次读取 \(checked.formatted(.dateTime.month().day().hour().minute()))")
                                .font(.caption2).foregroundStyle(Color.muted)
                        }
                    }
                } else {
                    QuotaBar(value: account.quota, live: online && linked)
                }
            }
        }.padding(15).glassCard()
            .accessibilityElement(children: .contain).accessibilityIdentifier("account." + account.id)
    }

    private func update(_ account: CatalogAccount, device: DeviceState, action: AccountEdit.Action, poolId: String? = nil) {
        Task {
            do { try await store.updateAccount(account, device: device, action: action, poolId: poolId) }
            catch { store.alert = error.localizedDescription }
        }
    }

    private func window(_ label: String, remaining: Int?, reset: Date?, live: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).font(.caption.weight(.medium))
                Spacer()
                if let reset {
                    Text("\(reset.formatted(.dateTime.month().day().hour().minute())) 重置")
                        .font(.caption2.monospacedDigit()).foregroundStyle(Color.muted)
                }
            }
            QuotaBar(value: remaining, live: live)
        }
    }

}

private func subscriptionRemaining(_ until: Date) -> String {
    let seconds = until.timeIntervalSinceNow
    if seconds <= 0 { return "已到期" }
    if seconds < 86400 { return "剩余不足 1 天" }
    return "剩余 \(Int(seconds / 86400)) 天"
}

private struct MobilePlanBadge: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        let pro = title.lowercased().hasPrefix("pro")
        let plus = title.lowercased() == "plus"
        Text(title).font(.caption2.weight(.bold)).foregroundStyle(pro || plus ? .white : Color.ink)
            .padding(.horizontal, 7).frame(height: 18)
            .background {
                LinearGradient(
                    colors: pro ? [Color(rgb: 0x5365D8), Color(rgb: 0x9B63E7)] :
                        plus ? [Color(rgb: 0x4266C8), Color(rgb: 0x8056D9)] : [Color.wash, Color.wash],
                    startPoint: .leading, endPoint: .trailing)
            }.clipShape(Capsule())
    }
}

private enum AccountListFilter: String, CaseIterable {
    case all = "全部", assigned = "已分配", unassigned = "未分配", plus = "Plus", pro = "Pro"
    func matches(_ account: CatalogAccount, pool: String) -> Bool {
        switch self {
        case .all: true
        case .assigned: account.poolId != nil
        case .unassigned: account.poolId == nil
        case .plus: account.planType == "Plus"
        case .pro: account.planType.hasPrefix("Pro")
        }
    }
}

private struct AccountSearch: View {
    @Binding var query: String
    @Binding var filter: AccountListFilter
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.quiet)
            TextField("搜索账号", text: $query).textInputAutocapitalization(.never)
            Menu {
                ForEach(AccountListFilter.allCases, id: \.self) { value in
                    Button { filter = value } label: {
                        Label(value.rawValue, systemImage: filter == value ? "checkmark" : "")
                    }
                }
            } label: { Label(filter.rawValue, systemImage: "line.3.horizontal.decrease.circle") }
                .labelStyle(.iconOnly).foregroundStyle(Color.muted)
        }.padding(.horizontal, 13).frame(minHeight: 42).background(Color.wash, in: Capsule())
            .padding(.bottom, 4)
    }
}

private struct MobileHarnessIcon: View {
    let harness: String?
    var body: some View {
        let icon = harness?.lowercased().contains("claude") == true ? "Claude" : "Codex"
        Image(icon).resizable().scaledToFit().padding(6)
            .frame(width: 38, height: 38).background(Color.wash, in: Circle()).accessibilityLabel(icon)
    }
}

private struct PoolContext: Identifiable {
    let id = UUID()
    let deviceId: String
    let generation: Int
    let snapshot: DeviceSnapshot
    let pool: Pool?
}

struct Pools: View {
    @Environment(\.dynamicTypeSize) private var size
    @Environment(MobileStore.self) private var store
    @State private var sheet: PoolContext?
    let now: Date

    var body: some View {
        LazyVStack(spacing: 11) {
            if let device = store.selected {
                DeviceStatus(device: device, now: now)
                if !device.binding.scopes.contains(.pools) {
                    EmptyNote(icon: "lock", title: "此 Mac 未授权查看资源池")
                } else if let snapshot = device.snapshot {
                    if device.canEditPools(at: now) {
                        HStack {
                            Spacer()
                            Button {
                                sheet = PoolContext(
                                    deviceId: device.id, generation: device.generation,
                                    snapshot: snapshot, pool: nil)
                            } label: {
                                Label("新建资源池", systemImage: "plus")
                                    .font(.footnote.weight(.semibold)).padding(.horizontal, 14)
                                    .frame(minHeight: 36).background(Color.wash, in: Capsule()).frame(minHeight: 44)
                            }.buttonStyle(Press()).accessibilityIdentifier("pool.new")
                        }
                    }
                    if snapshot.pools.isEmpty { EmptyNote(icon: "square.stack.3d.up", title: "暂无资源池") }
                    ForEach(snapshot.pools) { pool in
                        Button {
                            sheet = PoolContext(
                                deviceId: device.id, generation: device.generation, snapshot: snapshot,
                                pool: pool)
                        } label: {
                            poolCard(pool, snapshot: snapshot, online: device.ready(at: now))
                        }.buttonStyle(Press()).accessibilityIdentifier("pool." + pool.id)
                    }
                } else {
                    EmptyNote(icon: "arrow.triangle.2.circlepath", title: "等待 Mac 同步")
                }
            }
        }
        .screenScroll().id(store.selectedId)
        .sheet(item: $sheet) { context in
            PoolEditor(context: context).overlay { BackgroundCover() }
        }
    }

    private func poolCard(_ pool: Pool, snapshot: DeviceSnapshot, online: Bool) -> some View {
        let members = snapshot.members(of: pool)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 11) {
                Image(systemName: "square.stack.3d.up").font(.system(size: 18, weight: .medium))
                    .frame(width: 40, height: 40).background(Color.wash, in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 4) {
                    Text(pool.name).font(.subheadline.weight(.semibold)).cardText()
                    Text("\(members.count) 个账号").font(.caption).foregroundStyle(Color.muted)
                }.multilineTextAlignment(.leading)
                Spacer()
                Chevron()
            }
            QuotaBar(value: snapshot.poolQuota(pool), live: online)
            if !members.isEmpty {
                let layout =
                    size.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
                layout {
                    ForEach(members.prefix(3)) { member in
                        Text(member.displayName).font(.caption2).cardText(lines: 1).truncationMode(.middle)
                            .padding(.vertical, 5).padding(.horizontal, 9).background(Color.wash, in: Capsule())
                    }
                    if members.count > 3 { Text("+\(members.count - 3)").font(.caption2) }
                }.foregroundStyle(Color.muted)
            }
        }.padding(15).glassCard()
    }
}

private struct PoolEditor: View {
    @Environment(\.dynamicTypeSize) private var size
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let context: PoolContext
    @State private var members: Set<String>
    @State private var name: String
    @State private var busy = false
    @State private var confirmDeletion = false
    @State private var error: String?
    @State private var query = ""
    @State private var filter: AccountListFilter = .all
    @FocusState private var editing: Bool

    init(context: PoolContext) {
        self.context = context
        _name = State(initialValue: context.pool?.name ?? "")
        _members = State(initialValue: Set(context.pool.map { context.snapshot.members(of: $0).map(\.id) } ?? []))
    }

    private var canEdit: Bool {
        guard let device = store.device(context.deviceId) else { return false }
        return device.canEditPools(at: .now) && device.generation == context.generation
            && (context.snapshot.catalogVersion.map { device.snapshot?.catalogVersion == $0 }
                ?? (device.snapshot?.snapshotVersion == context.snapshot.snapshotVersion))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                if canEdit || busy {
                    TextField("资源池名称", text: $name).font(.title3.bold())
                        .focused($editing).submitLabel(.done).accessibilityIdentifier("pool.name")
                } else { Text(name).font(.title3.bold()).lineLimit(1) }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.title2).symbolRenderingMode(.hierarchical)
                        .foregroundStyle(Color.quiet).frame(width: 44, height: 44)
                }.accessibilityLabel("关闭").disabled(busy)
            }
            if let pool = context.pool {
                QuotaBar(value: context.snapshot.poolQuota(pool), live: canEdit)
            }
            AccountSearch(query: $query, filter: $filter)
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(context.snapshot.accounts) { account in
                        if (canEdit || busy || members.contains(account.id)) && matches(account) {
                            memberButton(account)
                        }
                    }
                }
            }.scrollIndicators(.hidden).scrollDismissesKeyboard(.interactively)
            if let error { Text(error).font(.footnote).foregroundStyle(Color.danger) }
            if canEdit || busy {
                if context.pool != nil {
                    Button("删除资源池", role: .destructive) { confirmDeletion = true }
                        .font(.footnote).frame(maxWidth: .infinity, minHeight: 32).disabled(busy)
                        .confirmationDialog("删除此资源池？", isPresented: $confirmDeletion, titleVisibility: .visible) {
                            Button("删除资源池", role: .destructive) { save(deleting: true) }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("池内账号将回到未分配，账号和登录信息都会保留。")
                        }
                }
                Button {
                    save(deleting: false)
                } label: {
                    if busy { ProgressView().tint(Color.paper) } else { Text(context.pool == nil ? "创建资源池" : "完成") }
                }
                .buttonStyle(ActionButton()).disabled(busy || name.trimmed.isEmpty || name.trimmed.count > 32)
                .accessibilityIdentifier("pool.save")
            } else {
                Text("仅可查看，请在设备上核对授权和同步状态").font(.footnote).foregroundStyle(Color.muted)
            }
        }
        .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 12)
        .background(Color.paper).interactiveDismissDisabled(busy)
        .presentationDetents(size.isAccessibilitySize || context.pool != nil ? [.large] : [.medium, .large]).presentationDragIndicator(
            .visible
        )
        .onAppear { if context.pool == nil { editing = true } }
        .onChange(of: store.devices.map(\.id)) { _, ids in if !ids.contains(context.deviceId) { dismiss() } }
    }

    private func save(deleting: Bool) {
        guard !busy, canEdit, let latest = store.device(context.deviceId)?.snapshot else { return }
        editing = false
        busy = true
        error = nil
        Task {
            do {
                try await store.savePool(deviceId: context.deviceId, poolId: context.pool?.id,
                    name: deleting ? (context.pool?.name ?? "") : name,
                    members: deleting ? [] : members, version: latest.snapshotVersion,
                    generation: context.generation, deleting: deleting)
                dismiss()
            } catch { self.error = error.localizedDescription }
            busy = false
        }
    }

    private func memberButton(_ account: CatalogAccount) -> some View {
        let selected = members.contains(account.id)
        let otherPool = context.snapshot.pools.first { $0.id == account.poolId && $0.id != context.pool?.id }
        return Button {
            if selected { members.remove(account.id) } else { members.insert(account.id) }
        } label: {
            VStack(spacing: 9) {
                HStack(spacing: 10) {
                    MobileHarnessIcon(harness: account.harness)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(account.displayName).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        HStack(spacing: 6) {
                            MobilePlanBadge(account.planType)
                            if let until = account.subscriptionUntil { Text(subscriptionRemaining(until)) }
                            if !selected { Text(otherPool?.name ?? "未分配") }
                        }.font(.caption2).foregroundStyle(Color.muted).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if canEdit || busy {
                        Image(systemName: selected ? "minus.circle.fill" : "plus.circle")
                            .foregroundStyle(selected ? Color.actionBlue : Color.quiet).accessibilityHidden(true)
                    }
                }
                if account.planType != "API Key" {
                    if account.fiveHour != nil || account.weekly != nil || account.weeklyOnly == true {
                        if account.showsShort { meter("5 小时", account.fiveHour) }
                        meter("周额度", account.weekly)
                    } else { QuotaBar(value: account.quota, live: true) }
                }
            }
            .padding(13).background(Color.wash, in: RoundedRectangle(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(selected ? Color.actionBlue.opacity(0.55) : .clear) }
            .contentShape(Rectangle())
        }
        .buttonStyle(Press()).disabled(!canEdit || busy).accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("member." + account.id)
    }

    private func meter(_ title: String, _ value: Int?) -> some View {
        HStack {
            Text(title).font(.caption2).foregroundStyle(Color.muted).frame(width: 44, alignment: .leading)
            QuotaBar(value: value, live: true)
        }
    }

    private func matches(_ account: CatalogAccount) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let pool = context.snapshot.pools.first { $0.id == account.poolId }?.name ?? "未分配"
        return (text.isEmpty || account.displayName.localizedCaseInsensitiveContains(text)
            || account.planType.localizedCaseInsensitiveContains(text) || pool.localizedCaseInsensitiveContains(text))
            && filter.matches(account, pool: pool)
    }
}

import SwiftUI
import LongRunCore
import LongRunCodex
import LongRunAPI

struct ClientDialog: View {
    @ObservedObject var model: PanelModel
    @FocusState private var focus: Bool
    @State private var openLoginOnExpiry = false
    var body: some View {
        let scanning = model.showingPairingCode
        VStack(alignment: .leading, spacing: 0) {
            detail
        }.padding(scanning ? 0 : 23)
            .frame(width: scanning ? nil : model.current.dialogWidth)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                if !scanning {
                    RoundedRectangle(cornerRadius: 21, style: .continuous)
                        .fill(Color.paper).shadow(color: .black.opacity(0.18), radius: 30, y: 14)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
    }

    private func title(_ text: String) -> some View {
        HStack(spacing: 10) {
            if model.routes.count > 1 {
                RoundButton(icon: "chevron-left", label: "返回") { model.back() }
            }
            Text(text).font(.heading(20)).lineLimit(1).longTip(text)
            Spacer()
            if model.current == .choose {
                Button {
                    if model.demo { model.loadRecentGuardCandidates() } else { model.refreshCodexChoices() }
                } label: {
                    ZStack {
                        Circle().fill(Color.subtle)
                        if model.loadingRecent {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Color.muted)
                        }
                    }.frame(width: 26, height: 26).contentShape(Circle())
                }.buttonStyle(.plain).disabled(model.demo && model.loadingRecent)
                    .accessibilityLabel(model.demo ? "刷新会话" : "刷新 Harness 客户端")
                    .accessibilityIdentifier("dialog.refresh")
                    .longTip(model.demo ? "刷新会话" : "刷新 Harness 客户端")
            }
            Button {
                model.home()
            } label: {
                Image(systemName: "xmark").font(.system(size: 12, weight: .medium)).foregroundStyle(Color.muted)
                    .frame(width: 26, height: 26).background(Color.subtle, in: Circle())
            }.buttonStyle(.plain).accessibilityLabel("关闭").accessibilityIdentifier("dialog.close")
        }.padding(.bottom, 18)
    }

    func explanation(_ title: String, _ copy: String, danger: Bool = false) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(danger ? Color.danger : .ink)
                    .lineLimit(2)
                Text(copy).foregroundStyle(Color.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 14)
        }
    }

    private func confirm(
        _ label: String, destructive: Bool = false, disabled: Bool = false, action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Pill("取消", large: true) { model.back() }
            Pill(label, nil, destructive ? .warning : .primary, large: true, action: action)
                .disabled(disabled).accessibilityIdentifier("dialog.confirm")
        }.padding(.top, 17)
    }

    @ViewBuilder var detail: some View {
        switch model.current {
        case .home: EmptyView()
        case .events(let scope, let range):
            title(scope.title + "明细")
            StatisticsEvents(model: model, scope: scope, range: range)
        case .quota(let id):
            if let account = model.profiles.first(where: { $0.id == id }) {
                title(account.displayName)
                if let reading = account.displayedReading(at: model.now) {
                    if account.current(at: model.now) == nil {
                        Text(model.accountStatus(account)).font(.label(12)).foregroundStyle(Color.muted)
                    }
                    FittingList(cap: 285) {
                        VStack(spacing: 9) {
                            ForEach(reading.windows) { window in
                                Card {
                                    WindowGauge(window: window).padding(.top, 14)
                                    Text(window.reset.map(model.quotaResetText) ?? "重置时间未知")
                                        .foregroundStyle(Color.muted).frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.vertical, 12)
                                }
                            }
                        }
                    }
                } else {
                    Text(model.accountStatus(account)).foregroundStyle(Color.muted)
                }
            } else {
                title("账号已移除")
            }
        case .choose: choose
        case .scope: scope
        case .addMember(let id): addMember(id)
        case .poolName(let id): namePool(id)
        case .createForAccount(let id): namePool(nil, accountID: id)
        case .poolEnvironment(let id): poolEnvironment(id)
        case .pairing: PairingDialog(model: model)
        case .pairedPhones:
            title("设备管理")
            PhoneList(model: model)
        case .startAPI(let id):
            title("启动本机 API")
            explanation(
                "仅供本机调用",
                "只返回模拟响应。共享密钥或转发端口可能让他人访问本机服务。",
                danger: true)
            confirm("确认启动") { model.confirmStartAPI(id) }
        case .stopGuard(let id):
            title("停止守护")
            if id.hasPrefix("codex:"),
                let poolID = UUID(uuidString: String(id.dropFirst("codex:".count))),
                let pool = model.book.pool(poolID) {
                explanation("停止「\(pool.name)」的守护 Codex？", "环境中的所有项目和会话都会停止守护，原会话保留。", danger: true)
                confirm("确认停止", destructive: true) { model.confirmStop(id) }
            } else if let task = model.conversations.first(where: { $0.id == id }) {
                explanation("停止「\(task.title)」？", "原会话会保留，资源池可用于其他会话。", danger: true)
                confirm("确认停止", destructive: true) { model.confirmStop(id) }
            }
        case .deletePool(let id):
            if let pool = model.book.pool(id) {
                let inUse = model.activeAPIs.contains(id) || model.guardedPool(id)
                title("删除资源池")
                explanation(
                    "删除「\(pool.name)」？",
                    inUse
                        ? (model.guardedPool(id) ? PoolIssue.apiGuardConflict.message : PoolIssue.activeService.message)
                        : "\(model.book.members(id).count) 个账号会回到「未分配」，已打开的任务窗口不受影响。", danger: true)
                confirm("确认删除", destructive: true, disabled: inUse) { model.deletePool(id) }
            }
        case .remove(let id):
            title("移除账号")
            if let item = model.book.accounts.first(where: { $0.id == id }) {
                let guarded = model.journal.state.guards.values.contains { $0.accountID == item.id }
                    || model.conversations.contains { $0.target.environment == .isolated(item.id) }
                let opened = model.isOpen(item)
                explanation(
                    "移除「\(item.displayName)」？",
                    guarded ? "请先停止该账号的守护。" : opened ? "请先关闭此账号的任务窗口。" :
                        item.source == .cockpit ? "仅从 LongRun 移除，Cockpit Tools 保留原账号。" :
                        item.source == .linkedCodex ? "本机 Codex 会保持登录。" :
                        item.source == .apiKey ? "将从专用钥匙串中移除此密钥。" :
                        "将删除已存密码和 2FA 密钥，并尝试退出专用登录。保留会话和工作区。",
                    danger: true)
                confirm("确认移除", destructive: true, disabled: opened || guarded) { model.remove(item) }
            }
        case .credentials:
            title("选择添加方式")
            VStack(spacing: 8) {
                if model.book.pending != nil {
                    if !model.book.pendingKey {
                        AddMethod("继续网页授权", "safari") { model.signIn(openOnExpiry: openLoginOnExpiry) }
                    }
                    AddMethod("取消未完成的添加", "xmark.circle") { model.discardPending() }
                } else {
                    AddMethod("已登录账号", "person.crop.circle.badge.checkmark", tip: "关联本机 Codex 账号与额度") {
                        model.linkCodex()
                    }
                    AddMethod("网页授权", "safari", tip: "在无痕窗口中完成官方授权",
                              copyLink: model.demo ? nil : { model.signIn(copyOnly: true, openOnExpiry: openLoginOnExpiry) }) {
                        model.signIn(openOnExpiry: openLoginOnExpiry)
                    }
                    AddMethod("账号密码与 2FA", "lock.shield", tip: "保存到本机钥匙串，续期失败时尝试自动登录") {
                        model.push(.webCredentials(nil))
                    }
                    AddMethod("Token / JSON", "curlybraces.square", tip: "导入 API 令牌或 JSON 文件") {
                        model.push(.importKey(json: true))
                    }
                    AddMethod("API Key", "key", tip: "输入 OpenAI API Key") {
                        model.push(.importKey(json: false))
                    }
                }
                if !model.book.pendingKey {
                    Toggle("网页授权续期失败时自动打开浏览器", isOn: $openLoginOnExpiry)
                        .font(.label(12)).toggleStyle(.checkbox).padding(.top, 4)
                }
            }
        case .cockpit:
            title("账号来源")
            Text("账号只能通过 LongRun 自己的登录方式添加。")
                .foregroundStyle(Color.muted)
        case .webCredentials(let id):
            title("账号密码与 2FA")
            WebCredentials(model: model, id: id)
        case .importKey(let json):
            title(json ? "Token / JSON" : "API Key")
            ImportKey(model: model, json: json)
        case .loginChanged(let id):
            title("本机登录已变更")
            if let profile = model.book.accounts.first(where: { $0.id == id && $0.source == .linkedCodex }) {
                explanation(profile.displayName, "要启动此账号，请用同一账号授权独立窗口。本机 Codex 会保持当前登录。")
                Button("打开本机当前窗口") { model.openCurrentCodex() }.padding(.top, 10)
                confirm("授权并启动此账号") { model.signIn(existing: profile, launchAfterLogin: true) }
            }
        case .resetQuota(let id):
            title("手动重置额度")
            if let profile = model.book.accounts.first(where: { $0.id == id }) {
                let count = profile.current(at: model.now)?.resetCredits
                let status = count.map { "剩余 \($0) 次" } ?? "未获取到重置次数"
                explanation(profile.displayName + " · " + status, "重置成功将消耗一次机会，无法撤销。", danger: true)
                confirm("确认重置", destructive: true, disabled: (count ?? 0) <= 0 || profile.needsLogin) {
                    model.manualQuotaReset(id)
                }
            }
        case .resetKey(let id):
            title("重置密钥")
            explanation("旧密钥将立即失效", "重置后，请在连接这个池的工具中更新密钥。", danger: true)
            confirm("重置密钥", destructive: true) { model.rotateKey(id) }
        case .task(let id):
            title(model.demo ? "模拟对话" : "守护详情")
            if let task = model.conversations.first(where: { $0.id == id }) {
                explanation(
                    task.title,
                    [task.status.label, model.detailLabel(task)].filter { !$0.isEmpty }.joined(separator: " · "))
                if let record = model.journal.state.records[id] {
                    Text("开始守护于 " + record.granted.formatted(date: .abbreviated, time: .shortened))
                        .font(.label(13)).foregroundStyle(Color.muted).padding(.top, 8)
                }
                if model.demo, case .waiting = task.status {
                    Pill("模拟额度恢复并核对新轮次", "circle-check", .primary, large: true) {
                        model.demoResume(task)
                    }.padding(.top, 14)
                }
            }
        }
    }

    @ViewBuilder private func poolEnvironment(_ id: UUID) -> some View {
        if let pool = model.book.pool(id) {
            title(pool.name)
            HStack(spacing: 8) {
                Icon("rectangle.3.group", 18)
                Text(pool.mode == .api ? "API 模式" : model.mainGuard?.poolID == id ? "Codex 主窗口" : "独立 Codex 环境").font(.heading(15))
                Spacer()
                Text(model.status(pool)).font(.label(12)).foregroundStyle(Color.muted)
            }.padding(.bottom, 12)
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("环境标识").foregroundStyle(Color.muted)
                        Spacer()
                        Text(pool.environmentID.uuidString.prefix(8))
                            .font(.system(size: 12, design: .monospaced)).foregroundStyle(Color.ink)
                    }
                    HStack {
                        Text("账号").foregroundStyle(Color.muted)
                        Spacer()
                        Text("\(model.book.members(id).count)").foregroundStyle(Color.ink)
                    }
                    HStack {
                        Text("环境会话").foregroundStyle(Color.muted)
                        Spacer()
                        Text("\(model.journal.state.records.values.filter { $0.poolID == id }.count)")
                            .foregroundStyle(Color.ink)
                    }
                }.font(.label(13)).padding(13)
            }
            if let binding = model.mainGuard, binding.poolID == id, !binding.isMonitor, binding.environmentID != nil {
                Toggle("允许已配对手机在主窗口空闲时切换同池账号", isOn: Binding(
                    get: { binding.permitsPhoneSwitch },
                    set: { model.setPhoneSwitch($0, for: binding) }
                )).toggleStyle(.switch).controlSize(.small).font(.label(12))
                    .disabled(model.busy != nil || model.remoteOperations.contains(id)).padding(.top, 9)
            }
            if pool.mode == .api, let api = model.services[id], let address = api.address {
                Card {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("本机 API").font(.heading(14))
                        Text(address).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    }.padding(13)
                }.padding(.top, 8)
            }
            if pool.mode == .codex, model.guardAccountID(id) != nil {
                Pill("打开 Codex 环境", "app-window", .primary, large: true) {
                    model.back()
                    model.openGuardCodex(id)
                }.padding(.top, 13)
            }
        } else {
            title("资源池已移除")
        }
    }

    private var validName: Bool {
        let value = model.candidateName.trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...32).contains(value.count) && value.rangeOfCharacter(from: .controlCharacters) == nil
            && !value.contains(where: \.isNewline)
    }

    private func nameField(_ placeholder: String, save: @escaping () -> Void) -> some View {
        HStack {
            TextField(placeholder, text: $model.candidateName).textFieldStyle(.plain).focused($focus)
                .accessibilityIdentifier("dialog.name")
                .onSubmit { if validName && model.busy == nil { save() } }
            Text("\(model.candidateName.count) / 32").font(.system(size: 11)).monospacedDigit()
                .foregroundStyle(model.candidateName.count > 32 ? Color.danger : .caption)
        }.padding(.horizontal, 12).frame(height: 40).background(Color.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(focus ? Color.brand : .line, lineWidth: 1.3))
            .onAppear { focus = true }
    }

    @ViewBuilder private func namePool(_ id: UUID?, accountID: UUID? = nil) -> some View {
        let valid = (try? model.book.uniqueName(model.candidateName, excluding: id)) != nil
        title(id == nil ? "新建资源池" : "重命名资源池")
        if let accountID, let account = model.book.accounts.first(where: { $0.id == accountID }) {
            Text("移入 · " + account.displayName).lineLimit(1).padding(.bottom, 12)
        }
        nameField("资源池名称") {
            if valid { model.savePool(id) }
        }
        if !model.candidateName.isEmpty && !valid {
            Text(validName ? PoolIssue.duplicateName.message : PoolIssue.invalidName.message)
                .foregroundStyle(Color.danger).font(.system(size: 12)).padding(.top, 7)
        }
        confirm(id == nil ? (accountID == nil ? "创建" : "创建并移入") : "保存", disabled: !valid) { model.savePool(id) }
    }
}

extension ClientDialog {
    @ViewBuilder var choose: some View {
        if model.demo {
            sessionChoose
        } else {
            codexChoose
        }
    }

    @ViewBuilder private var codexChoose: some View {
        title("选择 Harness 客户端")
        let choices = model.codexChoices
        let available = choices.filter { !$0.isGuarded }
        let guarded = choices.filter(\.isGuarded)
        let guardedMain = model.mainGuard != nil
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if !guardedMain { mainCodexCard(false) }
                ForEach(available) { choice in
                    codexChoiceCard(choice, disabled: false)
                }
                if guardedMain || !guarded.isEmpty {
                    Text("已守护").font(.label(12)).foregroundStyle(Color.caption).padding(.top, 8)
                    if guardedMain { mainCodexCard(true) }
                    ForEach(guarded) { choice in
                        codexChoiceCard(choice, disabled: true)
                    }
                }
            }
        }.frame(height: 250).id(model.codexChoiceRevision)
        Pill("新增 Harness 客户端守护", "plus", .primary, large: true) {
            model.addNewCodexGuard()
        }.padding(.top, 12)
    }

    @ViewBuilder private func codexChoiceCard(_ choice: CodexEnvironmentChoice, disabled: Bool) -> some View {
        let account = model.book.accounts.first(where: { $0.id == choice.accountID })
        Button {
            if !disabled { model.selectCodex(choice) }
        } label: {
            HStack(spacing: 11) {
                if let account {
                    Avatar(profile: account, size: 32)
                } else {
                    Image(systemName: disabled ? "checkmark.shield.fill" : "rectangle.3.group.fill")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(disabled ? Color.caption : Color.brand)
                        .frame(width: 32, height: 32)
                        .background((disabled ? Color.subtle : Color.wash), in: Circle())
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(account?.displayName ?? "独立 Codex")
                        .font(.heading(14)).lineLimit(1).truncationMode(.middle).longTip(account?.displayName ?? "")
                    HStack(spacing: 5) {
                        if let poolID = choice.poolID, let pool = model.book.pool(poolID) {
                            Text(pool.name)
                        } else {
                            Text("未绑定资源池")
                        }
                        Text("· \(choice.sessionCount) 个会话")
                    }.font(.label(12)).foregroundStyle(Color.muted)
                }
                Spacer(minLength: 4)
                Text(disabled ? "已守护" : "可守护")
                    .font(.label(12)).foregroundStyle(disabled ? Color.caption : Color.muted)
                if !disabled { Image(systemName: "chevron.right").foregroundStyle(Color.muted) }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(disabled ? Color.subtle.opacity(0.65) : Color.surface, in: RoundedRectangle(cornerRadius: 15))
            .opacity(disabled ? 0.58 : 1)
        }.buttonStyle(.plain).disabled(disabled)
    }

    private func mainCodexCard(_ guarded: Bool) -> some View {
        Button { model.selectMainCodex() } label: {
            HStack(spacing: 11) {
                HarnessIcon(harness: "codex", size: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Codex 主窗口").font(.heading(14))
                    Text("使用本机项目、会话和上下文").font(.label(12)).foregroundStyle(Color.muted)
                }
                Spacer()
                Text(guarded ? "已守护" : "可守护").font(.label(12)).foregroundStyle(Color.brand)
                if !guarded { Image(systemName: "chevron.right").foregroundStyle(Color.muted) }
            }
            .padding(12).frame(maxWidth: .infinity)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: 15))
        }
        .buttonStyle(.plain).disabled(guarded).opacity(guarded ? 0.58 : 1)
        .accessibilityIdentifier("guard.codex.main")
    }

    @ViewBuilder private var sessionChoose: some View {
        title("选择会话")
        let groups = model.projectGroups
        if model.recentError {
            Text("无法读取本机会话，请检查 Codex 登录状态后刷新。").foregroundStyle(Color.danger)
        }
        if !groups.isEmpty || model.recentCursor != nil {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(groups) { group in
                        HStack {
                            Image(systemName: "folder")
                            Text(group.name).font(.heading(14)).lineLimit(1).longTip(group.name)
                            LaneCount(count: group.tasks.count, color: .muted)
                        }.padding(.top, 8).accessibilityAddTraits(.isHeader)
                        ForEach(group.tasks) { task in
                            Button { model.selectGuard(task) } label: {
                                HStack(spacing: 9) {
                                    Icon("message-circle", 15)
                                    Text(task.title).font(.label(14)).lineLimit(1).longTip(task.title)
                                    Spacer()
                                    if task.target.environment != .daily { Text("独立窗口").font(.label(11)) }
                                    if task.recent > .distantPast {
                                        Text(task.recent, style: .relative).font(.label(11)).foregroundStyle(Color.muted)
                                            .fixedSize().longTip(task.recent.formatted())
                                    }
                                    Image(systemName: "chevron.right").foregroundStyle(Color.muted)
                                }.padding(.leading, 20).frame(minHeight: 33).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                    if model.recentCursor != nil {
                        Button("加载更多") { model.loadRecentGuardCandidates(more: true) }
                            .disabled(model.loadingRecent)
                    }
                }
            }.frame(height: 290)
        } else if !model.recentError {
            Text(model.loadingRecent ? "正在加载会话…" : "暂无可选会话")
                .font(.label(14)).foregroundStyle(Color.muted)
                .frame(maxWidth: .infinity).frame(height: 290)
        }
        if model.demo {
            Pill("新建模拟会话", "plus", .primary, large: true) { model.startOrReturn() }.padding(.top, 12)
        } else if let id = model.window {
            Pill("打开当前环境", "app-window", .primary, large: true) {
                do { try Desktop.activate(id) } catch { model.failure(error) }
            }.padding(.top, 12)
        }
    }

    @ViewBuilder private func addMember(_ id: UUID) -> some View {
        if let pool = model.book.pool(id) {
            let origins: [UUID?] = [nil] + model.book.pools.filter { $0.id != id }.map { $0.id }
            let moved = model.book.members(id).filter { model.moveOrigins.keys.contains($0.id) }.count
            title("移入账号 · \(pool.name)")
            if model.moveOrigins.isEmpty {
                Text("暂无可移入账号").foregroundStyle(Color.muted)
            } else {
                ScrollView {
                    VStack(spacing: 10) {
                        ForEach(origins, id: \.self) { origin in
                            let rows = model.book.accounts.filter {
                                guard let source = model.moveOrigins[$0.id] else { return false }
                                return source == origin
                            }
                            if !rows.isEmpty {
                                Card {
                                    HStack {
                                        Text(model.book.pool(origin)?.name ?? "未分配").font(.heading(14)).lineLimit(1)
                                        Text("\(rows.count)").font(.figure(12)).foregroundStyle(Color.muted)
                                        Spacer()
                                    }.padding(.top, 12).padding(.bottom, 4)
                                    ForEach(rows) { profile in
                                        let done = profile.poolID == id
                                        Button {
                                            model.move(profile.id, to: done ? origin : id)
                                        } label: {
                                            HStack(spacing: 9) {
                                                Avatar(profile: profile, size: 30)
                                                Text(profile.displayName).lineLimit(1).truncationMode(.middle)
                                                    .font(.label(14)).longTip(profile.displayName)
                                                Spacer()
                                                Text(done ? "✓ 已移入" : "移入").font(.label(13))
                                                    .padding(.horizontal, 12).frame(height: 28)
                                                    .foregroundStyle(done ? Color.brand : Color.ink)
                                                    .background(done ? Color.wash : Color.subtle, in: Capsule())
                                            }.frame(height: 46).contentShape(Rectangle())
                                        }.buttonStyle(.plain).longTip(done ? "还原到原分组" : "移入「\(pool.name)」")
                                    }
                                }
                            }
                        }
                    }.padding(2)
                }.frame(height: 287).scrollBounceBehavior(.basedOnSize)
            }
            HStack {
                Spacer()
                if moved > 0 { Text("已移入 \(moved) 个").foregroundStyle(Color.muted) }
                Pill("完成", nil, .primary) { model.back() }
            }.padding(.top, 14)
        }
    }

    @ViewBuilder var scope: some View {
        let pools = model.guardPools
        title(model.selectedMainCodex && model.mainCandidate != nil ? "切换主窗口账号" : "添加守护 Harness 客户端")
        if model.selectedMainCodex {
            if model.shouldChooseTurns {
                    FittingList(cap: 104) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(model.mainTurns) { row in
                                Toggle(row.title, isOn: Binding(get: { model.selectedTurns.contains(row.id) }, set: {
                                    if $0 { model.selectedTurns.insert(row.id) } else { model.selectedTurns.remove(row.id) }
                                })).toggleStyle(.checkbox).lineLimit(1)
                            }
                        }
                    }
                    Text("切换账号会停止所选回合并重开主窗口。请勾选全部运行中的会话，切换后只重新打开会话。")
                        .font(.label(12)).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
            }
            if let hint = model.mainTurnHint {
                Text(hint).font(.label(12)).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
            }
        } else if let choice = model.codexChoice(model.selectedCodexID),
            let account = model.book.accounts.first(where: { $0.id == choice.accountID }) {
            HStack(spacing: 8) {
                Avatar(profile: account, size: 26)
                Text(account.displayName).font(.heading(15)).lineLimit(1).truncationMode(.middle)
                    .longTip(account.displayName)
                Text("· \(choice.sessionCount) 个会话").font(.label(12)).foregroundStyle(Color.muted)
            }.padding(.bottom, 12)
        } else if let task = model.pendingGuard {
            Text(task.title).font(.heading(15)).lineLimit(1).padding(.bottom, 12)
        }
        if model.selectingUnguardedTurns {
            confirm("停止回合并换号", disabled: model.selectedTurns.count != model.mainTurns.count) { model.launch() }
        } else if pools.isEmpty {
            let linkedOnly = model.book.pools.contains { pool in
                pool.mode == .codex && !model.guardedPool(pool.id) && model.guardMembers(in: pool.id).isEmpty
                    && model.book.members(pool.id).contains(where: { $0.source == .linkedCodex })
            }
            Text(linkedOnly ? "本机关联为只读，可在账号页选择网页授权" : "暂无可用资源池")
                .font(.label(14)).foregroundStyle(Color.muted)
                .frame(maxWidth: .infinity, minHeight: 220, alignment: .center)
        } else {
            FittingList(cap: 260) {
                VStack(spacing: 9) {
                    ForEach(pools) { pool in
                        let selected = model.selectedPoolID == pool.id
                        Button { model.selectedPoolID = pool.id } label: {
                            VStack(spacing: 13) {
                                HStack {
                                    Icon("stack-2", 18)
                                    Text(pool.name).font(.heading(16)).lineLimit(1).longTip(pool.name)
                                    Spacer()
                                    Text(model.status(pool)).font(.figure(12)).foregroundStyle(Color.muted)
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 17)).foregroundStyle(selected ? Color.ink : .caption)
                                }
                                PoolReading(model: model, pool: pool)
                            }.padding(15).modifier(Surface())
                                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.ink, lineWidth: selected ? 1.5 : 0))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            let handoff = model.shouldChooseTurns
            confirm(handoff ? "停止回合并换号" : model.selectedMainCodex && model.changingMain != nil ? "切换账号" : "开始守护 Codex",
                    disabled: (handoff && model.selectedTurns.count != model.mainTurns.count) || !pools.contains(where: { $0.id == model.selectedPoolID })) { model.launch() }
        }
    }

}

struct ProjectGroup: Identifiable {
    let id: String
    let name: String
    let tasks: [Conversation]
}

extension PanelModel {
    var projectGroups: [ProjectGroup] {
        Dictionary(grouping: (guardCandidates + localCandidates).sorted { $0.recent > $1.recent }, by: { $0.target.workspace }).map { id, tasks in
            ProjectGroup(id: id, name: tasks.first?.project ?? "其他项目", tasks: tasks)
        }.sorted { a, b in
            let left = a.tasks.first?.recent ?? .distantPast
            let right = b.tasks.first?.recent ?? .distantPast
            if left != right { return left > right }
            return a.name == b.name ? a.id < b.id : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

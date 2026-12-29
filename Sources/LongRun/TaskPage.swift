import SwiftUI
import LongRunCore

enum TaskFilter: String, CaseIterable {
    case all = "全部任务", active = "运行中", quota = "等待额度", attention = "待处理", other = "其他状态"

    var color: Color {
        switch self {
        case .active: .live
        case .quota: .waiting
        case .attention: .danger
        default: .muted
        }
    }
}

extension GuardStatus {
    var lane: TaskFilter {
        if needsPerson { return .attention }
        switch self {
        case .running: return .active
        case .waiting: return .quota
        default: return .other
        }
    }
}

extension PanelModel {
    var visibleTasks: [Conversation] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return sorted.filter { task in
            guard taskFilter == .all || task.status.lane == taskFilter else { return false }
            return query.isEmpty
                || [task.project, task.title, sourceLabel(task), task.status.label, detailLabel(task)]
                    .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    func profile(for task: Conversation) -> Profile? {
        switch task.target.environment {
        case .daily: return daily
        case .isolated(let id): return book.accounts.first { $0.id == id }
        }
    }

    func guardQuota(_ task: Conversation) -> (remaining: Double?, tip: String) {
        let pool = book.pool(journal.state.records[task.id]?.poolID)
        let scope = pool.map { TaskScope.pool($0.id) } ?? profile(for: task).map { TaskScope.single($0.id) }
        let members = pool.map { subscriptionMembers(in: $0.id) } ?? profiles
        let averages = scope?.quotaAverages(in: members, at: now)
        let remaining = averages?.remainingPercent()
        let quota = remaining.map { "可用额度 " + QuotaBar(percent: $0).value } ?? "额度未知"
        var lines = [task.status.label + " · " + quota]
        let short = averages?.remainingPercent(minutes: 300)
        let week = averages?.remainingPercent(minutes: 10080)
        if short != nil || week != nil {
            func percent(_ value: Double?) -> String { value.map { QuotaBar(percent: $0).value } ?? "—" }
            let label = pool == nil ? "剩余" : "平均剩余"
            lines.append("5 小时\(label) \(percent(short))　周\(label) \(percent(week))")
        }
        let detail = detailLabel(task)
        if !detail.isEmpty { lines.append(detail) }
        return (remaining, lines.joined(separator: "\n"))
    }
}

struct TaskPage: View {
    @Environment(\.shortWindow) private var shortWindow
    @ObservedObject var model: PanelModel

    var body: some View {
        let tasks = model.visibleTasks
        let pools = model.guardedPools
        VStack(alignment: .leading, spacing: 0) {
            BoardHeader {
                if !model.conversations.isEmpty {
                    SearchBox(model: model, placeholder: "搜索项目、会话、账号或资源池")
                        .frame(maxWidth: 380).padding(.trailing, 5)
                    FilterMenu(model: model, target: .tasks)
                }
                Spacer(minLength: 6)
                Pill("添加守护 Codex", "plus", .primary) { model.beginGuard() }.accessibilityIdentifier("tasks.add")
                    .disabled(model.demo && model.book.accounts.isEmpty && !model.canChoose && model.window == nil)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: shortWindow ? 11 : 18) {
                    ForEach(model.retainedDrafts) { draft in
                        DisclosureGroup("未发送草稿 · " + draft.thread.suffix(8)) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(verbatim: draft.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                Button("移除草稿") { model.retainedDrafts.removeAll { $0.id == draft.id } }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.padding(12).modifier(Surface())
                    }
                    if pools.isEmpty {
                        EmptyBlock(
                            icon: "shield-plus", title: model.book.accounts.isEmpty ? "暂无账号" : "暂无守护 Codex")
                    } else if tasks.isEmpty && !model.search.isEmpty {
                        EmptyBlock(icon: "message-circle", title: "没有匹配的项目或会话")
                        Button("清除搜索和筛选") {
                            model.search = ""; model.taskFilter = .all
                        }
                        .buttonStyle(.plain).frame(maxWidth: .infinity)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 304, maximum: 304), spacing: 14)],
                                  alignment: .leading, spacing: 14) {
                            ForEach(pools) { pool in
                                GuardCodexCard(model: model, pool: pool)
                            }
                        }
                    }
                }.padding(.vertical, 2).padding(.bottom, 26)
            }.scrollBounceBehavior(.basedOnSize)
        }
    }

}

extension PanelModel {
    func closeDemoWindow() {
        guard demo, let id = window else { return }
        for task in conversations.filter({ $0.target.environment == .isolated(id) }) { revoke(task) }
        window = nil
        windowPoolID = nil
        flash("已关闭模拟窗口")
    }
}

struct GuardCodexCard: View {
    @ObservedObject var model: PanelModel
    let pool: ResourcePool
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var sessions: [Conversation] { model.conversations(in: pool.id) }
    private var status: GuardStatus { model.codexStatus(pool) }
    private var runningCount: Int {
        sessions.filter { $0.status.isRunning }.count
    }
    private var harnessProfile: Profile? {
        guard let id = model.guardAccountID(pool.id) else { return nil }
        return model.book.accounts.first { $0.id == id }
    }

    var body: some View {
        let binding = model.journal.state.guards[pool.id]
        let quota = binding?.isMonitor == true
            ? QuotaSummary(remaining: harnessProfile?.current(at: model.now)?.limiting?.remaining, tip: "当前主窗口账号剩余额度")
            : model.poolQuota(pool)
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 6) {
                SessionStatusDots(model: model, sessions: sessions)
                if let note = model.rotationNotes[pool.id] {
                    Spacer(minLength: 0)
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13)).foregroundStyle(Color.waiting)
                        .frame(width: 22, height: 20).contentShape(Rectangle())
                        .longTip(note).accessibilityLabel(note)
                        .accessibilityIdentifier("guard.codex.warning")
                }
            }
            HStack(spacing: 7) {
                if let harnessProfile {
                    Avatar(profile: harnessProfile, size: 27)
                } else {
                    Image(systemName: "rectangle.3.group.fill")
                        .foregroundStyle(Color.muted).frame(width: 27, height: 27)
                        .background(Color.subtle, in: Circle())
                }
                model.searchText(pool.name).font(.display(16)).lineLimit(1).longTip(pool.name)
                Spacer(minLength: 4)
                Button {
                    model.openGuardCodex(pool.id)
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 28, height: 28)
                        .background(Color.subtle, in: Circle())
                }
                .buttonStyle(.plain)
                .longTip(model.mainGuard?.poolID == pool.id ? "打开 Codex 主窗口" : "打开独立 Codex")
                .accessibilityLabel(model.mainGuard?.poolID == pool.id ? "打开 Codex 主窗口" : "打开独立 Codex")
                .accessibilityIdentifier("guard.codex.open")
                Button("停止守护") { model.requestStopCodex(pool.id) }
                    .buttonStyle(.plain).font(.label(12)).foregroundStyle(Color.muted)
                    .padding(.horizontal, 10).frame(height: 28).background(Color.subtle, in: Capsule())
                    .operationTip(.stopGuard).accessibilityIdentifier("guard.codex.stop")
                if binding?.isMonitor == true, harnessProfile?.source == .linkedCodex {
                    Text("只读").font(.label(12)).foregroundStyle(Color.muted)
                        .longTip("在账号页完成网页授权后可启用续跑")
                } else if binding?.isMonitor == true {
                    Button("启用续跑") { model.recoverGuard(pool.id) }
                        .buttonStyle(.plain).font(.label(12)).foregroundStyle(Color.brand)
                        .disabled(model.busy != nil).longTip("重开 Codex 并连接守护服务")
                        .accessibilityIdentifier("guard.codex.enable")
                } else if status == .disconnected || model.rotationNotes[pool.id] != nil || harnessProfile?.current(at: model.now)?.lowForGuard == true {
                    Button(model.rotatingPool == pool.id ? "切换中" : "恢复") { model.recoverGuard(pool.id) }
                        .buttonStyle(.plain).font(.label(12)).foregroundStyle(Color.brand)
                        .disabled(model.busy != nil || model.rotatingPool != nil).longTip("重新检查额度并恢复守护")
                        .accessibilityIdentifier("guard.codex.recover")
                }
            }
            Button { model.openPoolEnvironment(pool.id) } label: {
                HStack(spacing: 18) {
                    GuardRing(model: model, status: status, remaining: quota.remaining, granted: binding?.granted)
                        .longTip(quota.tip)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(binding?.isMonitor == true ? "仅监控额度" : runningCount > 0 ? "\(runningCount) 个会话正在运行" : "\(sessions.count) 个守护会话")
                            .font(.heading(16))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }.padding(17).modifier(Surface(radius: 21)).onHover { hovered = $0 }
            .shadow(color: .black.opacity(hovered ? 0.07 : 0), radius: 7, y: 3)
            .offset(y: hovered && !reduceMotion ? -2 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hovered)
            .contentShape(RoundedRectangle(cornerRadius: 21))
            .onTapGesture { model.openPoolEnvironment(pool.id) }
    }
}

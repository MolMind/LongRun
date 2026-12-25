import SwiftUI
import LongRunCore
import LongRunAPI

extension GuardStatus {
    var label: String {
        switch self {
        case .observing: "正在守护"
        case .running: "运行中"
        case .resting: "定时等待"
        case .retrying: "Codex 正在重试"
        case .approval: "请到原对话审批"
        case .answer: "请到原对话回答"
        case .reviewing: "自动审核中"
        case .disconnected: "连接已断开"
        case .waiting: "等待额度"
        case .yielding: "等待用户输入处理完毕"
        case .verifying: "正在核对新轮次"
        case .uncertain: "发送结果待确认"
        case .cancelled: "已停止"
        case .completed: "任务已完成"
        case .ended: "本轮已结束"
        case .missingProof: "无法核对草稿，请在原窗口继续"
        case .changed: "账号或运行设置已变更"
        case .unknown: "无法确认对话状态"
        case .restored: "已确认续跑"
        case .activeUnverified: "已连接"
        }
    }
    var shortLabel: String {
        switch self {
        case .missingProof: "请手动继续"
        case .yielding: "等待输入完成"
        case .changed: "设置已变更"
        case .unknown: "状态未知"
        case .verifying: "正在核对"
        default: label
        }
    }
    var statusText: Color {
        lane == .other ? .ink : hue
    }
    var hue: Color {
        lane.color
    }

    var sessionColor: Color {
        switch self {
        case .running, .restored, .observing, .reviewing, .verifying, .activeUnverified:
            return .live
        case .completed, .ended, .cancelled:
            return .green
        case .approval, .answer, .waiting, .yielding, .resting, .retrying:
            return .waiting
        case .disconnected, .uncertain, .missingProof, .changed, .unknown:
            return .danger
        }
    }

    var isRunning: Bool {
        switch self {
        case .running, .restored: return true
        default: return false
        }
    }
}

extension PanelModel {
    func sourceLabel(_ task: Conversation) -> String {
        if let pool = book.pool(journal.state.records[task.id]?.poolID) {
            return [pool.name, profile(for: task)?.displayName].compactMap { $0 }.joined(separator: " · ")
        }
        switch task.target.environment {
        case .daily: return daily?.displayName ?? "当前账号"
        case .isolated(let id):
            let account = book.accounts.first { $0.id == id }
            let origin = id == window ? book.pool(windowPoolID)?.name : nil
            return [origin ?? "独立窗口", account?.displayName].compactMap { $0 }.joined(separator: " · ")
        }
    }

    func detailLabel(_ task: Conversation) -> String {
        if case .waiting(let date) = task.status {
            return date.map { "预计 " + clock($0) + " 复查" } ?? "等待额度更新"
        }
        if let resumed = task.resumed, task.status == .running { return clock(resumed) + " 已续跑" }
        return task.note ?? ""
    }

    func status(_ pool: ResourcePool) -> String {
        let members = book.members(pool.id)
        let accounts = subscriptionMembers(in: pool.id)
        if accounts.isEmpty && members.contains(where: { $0.source == .cockpit }) { return "待授权" }
        if accounts.isEmpty && members.contains(where: { $0.source == .linkedCodex }) { return "本机只读" }
        if accounts.isEmpty { return members.isEmpty ? "暂无账号" : "\(members.count) 个 API Key" }
        let usable = accounts.filter { $0.current(at: now)?.usable(at: now, for: $0.account) == true }.count
        if accounts.allSatisfy(\.needsLogin) { return "需要登录" }
        if usable == 0 && TaskScope.pool(pool.id).availability(in: accounts, at: now) == .unknown { return "可用性待确认" }
        return "\(usable) / \(accounts.count) 可用"
    }

    func accountStatus(_ profile: Profile) -> String {
        guard let reading = profile.current(at: now) else {
            if let sample = profile.displayedReading(at: now) {
                let prefix = modelUnavailableIDs.contains(profile.id) ? "模型不可用 · " : ""
                let timestamp = Calendar.current.isDate(sample.checked, inSameDayAs: now)
                    ? clock(sample.checked) : sample.checked.formatted(date: .numeric, time: .shortened)
                return prefix + "上次读数 " + timestamp
            }
            if profile.needsLogin || profile.source == .apiKey || profile.source == .cockpit {
                return profile.unavailable(at: now)
            }
            if modelUnavailableIDs.contains(profile.id) { return "模型不可用" }
            if !online { return "网络已断开" }
            return profile.unavailable(at: now)
        }
        if profile.source == .linkedCodex, book.pool(profile.poolID)?.mode != .api { return "本机只读" }
        if reading.limiting?.remaining == 0 { return "额度用尽" }
        if reading.allowed == nil { return "待确认" }
        guard reading.usable(at: now, for: profile.account) else { return "暂不可用" }
        return window == profile.id ? "当前窗口" : "可用"
    }
}

extension Profile {
    func unavailable(at time: Date) -> String {
        if source == .cockpit { return "未登录" }
        if source == .apiKey { return "API Key · 无订阅额度" }
        if needsLogin { return source == .linkedCodex ? "请核对本机登录" : "需要登录" }
        if readFailed { return "读取失败" }
        if history.last == nil { return "暂无读数" }
        if current(at: time) == nil { return "读数过期" }
        return "尚未确认"
    }
}

struct StatusDot: View {
    let status: GuardStatus
    var body: some View {
        Circle().fill(status.hue).frame(width: 8, height: 8)
            .background(Circle().fill(status.hue.opacity(0.13)).padding(-3.5)).frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }
}

struct QuotaBar: View {
    let percent: Double
    var width: CGFloat = 86
    var compact = false
    var value: String { QuotaSummary.percent(percent) }
    var body: some View {
        HStack(spacing: 7) {
            QuotaTrack(percent: percent).frame(width: width, height: compact ? 5 : 6)
            Text(value).font(.figure(compact ? 11 : 12))
                .foregroundStyle(Color.ink)
                .frame(minWidth: compact ? 33 : 37, alignment: .trailing).fixedSize()
        }.accessibilityElement(children: .ignore).accessibilityLabel("剩余 " + value)
            .longTip("剩余额度 " + value)
    }
}

struct MutedLabel: View {
    let text: String
    var color = Color.muted
    init(_ text: String, _ color: Color = .muted) { self.text = text; self.color = color }
    var body: some View {
        Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(color)
            .padding(.vertical, 3).padding(.horizontal, 7).background(color.opacity(0.105), in: Capsule()).fixedSize()
    }
}

struct QuotaTrack: View {
    let percent: Double
    var body: some View {
        GeometryReader { geo in
            Capsule().fill(Color.track)
                .overlay(alignment: .leading) {
                    Capsule().fill(Color.ink).frame(width: geo.size.width * min(1, max(0, percent / 100)))
                    .overlay { ParticleField(flow: .horizontal, animate: true).clipShape(Capsule()) }
                }
        }.accessibilityHidden(true).longTip("剩余额度 " + QuotaSummary.percent(percent))
    }
}

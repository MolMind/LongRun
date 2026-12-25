import SwiftUI
import LongRunCore

struct QuotaSummary {
    let remaining: Double?
    let tip: String
    var cached = false

    var value: String { Self.percent(remaining) }
    var valueColor: Color {
        guard let remaining, !cached else { return .caption }
        return remaining <= 20 ? .danger : .ink
    }

    static func percent(_ amount: Double?) -> String {
        amount.map { $0.formatted(.number.precision(.fractionLength(0...1))) + "%" } ?? "—"
    }
}

struct AccountQuotaWindow: Identifiable {
    let window: QuotaWindow
    let reset: String
    let summary: QuotaSummary

    var id: String { window.id }
    var title: String {
        switch window.minutes {
        case 300: "5 小时"
        case 10080: "周额度"
        default: window.title
        }
    }
}

extension PanelModel {
    func poolQuota(_ pool: ResourcePool) -> QuotaSummary {
        // Filters and drag previews must not change the pool denominator.
        let all = book.members(pool.id)
        let members = subscriptionMembers(in: pool.id)
        let amount = TaskScope.pool(pool.id).remainingPercent(in: members, at: now)
        guard !members.isEmpty else {
            if all.contains(where: { $0.source == .cockpit }) { return .init(remaining: nil, tip: "请先在账号页授权") }
            if all.contains(where: { $0.source == .linkedCodex }) { return .init(remaining: nil, tip: "本机关联账号为只读") }
            return .init(remaining: nil, tip: all.isEmpty ? "暂无账号" : "API Key 无订阅额度")
        }
        var lines = [amount == nil ? "总额度待确认" : "总额度剩余 " + QuotaSummary.percent(amount)]
        let short = averageRemaining(in: members, minutes: 300)
        let weekly = averageRemaining(in: members, minutes: 10080)
        lines.append("5 小时平均剩余  " + QuotaSummary.percent(short))
        lines.append("周平均剩余  " + QuotaSummary.percent(weekly))
        let missing = members.filter { $0.current(at: now) == nil }.count
        if missing > 0 {
            lines.append("\(missing) 个账号暂无有效读数")
        } else if let date = members.flatMap({ $0.current(at: now)?.windows.compactMap(\.reset) ?? [] }).min() {
            lines.append("最近重置  " + clock(date))
        }
        if all.contains(where: { $0.source == .cockpit }) { lines.append("待授权快照不计入订阅额度") }
        if all.contains(where: { $0.source == .apiKey }) { lines.append("API Key 不计入订阅额度") }
        if pool.mode == .codex, all.contains(where: { $0.source == .linkedCodex }) {
            lines.append("本机只读账号不计入守护额度")
        }
        return .init(remaining: amount, tip: lines.joined(separator: "\n"))
    }

    func accountQuota(_ profile: Profile) -> [AccountQuotaWindow] {
        guard let reading = profile.displayedReading(at: now) else { return [] }
        let short = reading.windows.filter { $0.minutes == 300 }.min { $0.remaining < $1.remaining }
        let weekly = reading.windows.filter { $0.minutes == 10080 }.min { $0.remaining < $1.remaining }
        let other = reading.windows.filter { $0.minutes != 300 && $0.minutes != 10080 }
            .min { $0.remaining < $1.remaining }
        let cached = profile.current(at: now) == nil
        let status = cached ? accountStatus(profile) + "\n" : ""
        return [short, weekly ?? other].compactMap { $0 }.map { window in
            let reset = window.reset.map(quotaResetText) ?? "—"
            let tip = status + window.title + "剩余 " + QuotaSummary.percent(window.remaining)
                + (window.reset == nil ? " · 重置时间未知" : " · " + reset)
            return AccountQuotaWindow(window: window, reset: reset,
                summary: .init(remaining: window.remaining, tip: tip, cached: cached))
        }
    }

    func quotaResetText(_ date: Date) -> String {
        let timestamp = date <= now ? date.formatted(date: .numeric, time: .shortened) : clock(date)
        return timestamp + " 重置"
    }
}

struct AccountQuotaMeters: View {
    let windows: [AccountQuotaWindow]
    var animate = true
    var showsDetails = true

    var body: some View {
        VStack(alignment: .leading, spacing: showsDetails ? 7 : 5) {
            ForEach(windows) { quota in
                let title = Text(quota.title).font(.label(11)).foregroundStyle(Color.muted).lineLimit(1)
                let summary = showsDetails ? quota.summary : QuotaSummary(
                    remaining: quota.summary.remaining, tip: quota.title, cached: quota.summary.cached)
                let meter = QuotaMeter(summary: summary, height: 8, animate: animate,
                    subdued: !showsDetails, showsValue: false)
                Group {
                    if showsDetails {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline, spacing: 7) {
                                title
                                Text(quota.summary.value).font(.figure(12, .semibold))
                                    .foregroundStyle(quota.summary.valueColor).fixedSize()
                                Spacer(minLength: 0)
                                Text(quota.reset).font(.figure(11)).foregroundStyle(Color.muted).fixedSize()
                            }
                            meter
                        }
                    } else {
                        HStack(spacing: 7) {
                            title.frame(minWidth: 36, alignment: .leading)
                            meter
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(showsDetails ? quota.summary.tip : quota.title + " " + quota.summary.value)
            }
        }
    }
}

struct QuotaMeter: View {
    let summary: QuotaSummary
    var height: CGFloat = 13
    var animate = true
    var subdued = false
    var showsValue = true
    @Environment(\.colorScheme) private var appearance
    @Environment(\.longRunContrast) private var contrast

    var body: some View {
        let palette = RingStyle(.running, remaining: summary.remaining, dark: appearance == .dark)
        let fraction = palette.fraction ?? 0
        let tint = palette.colors[0]
        let empty = summary.remaining == 0
        HStack(spacing: 9) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(empty ? tint.opacity(0.24) : Color.ink.opacity(contrast ? 0.28 : 0.18))
                    if fraction > 0 {
                        let width = max(1, geo.size.width * fraction)
                        Capsule()
                            .fill(LinearGradient(colors: palette.colors, startPoint: .leading, endPoint: .trailing))
                            .overlay {
                                ParticleField(flow: .horizontal, animate: animate && !subdued && !summary.cached).clipShape(Capsule())
                            }
                            .frame(width: width)
                            .opacity(subdued && fraction > 0.2 ? 0.82 : 1)
                    }
                }
            }.frame(height: height).opacity(summary.cached ? 0.5 : 1)
            if showsValue {
                Text(summary.value)
                    .font(.figure(height > 10 ? 14 : 12, .semibold))
                    .foregroundStyle(summary.valueColor)
                    .fixedSize()
            }
        }
        .frame(minHeight: showsValue ? height + 9 : height)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore).accessibilityLabel((summary.cached ? "上次读数 " : "可用额度 ") + summary.value)
        .longTip(summary.tip)
    }
}

struct PoolReading: View {
    @ObservedObject var model: PanelModel
    let pool: ResourcePool

    var body: some View {
        QuotaMeter(summary: model.poolQuota(pool), height: 14, animate: !model.snapshot)
    }
}

import SwiftUI
import LongRunCore

enum EventScope: String {
    case incidents, distribution
    var title: String { self == .incidents ? "异常事件" : "事件分布" }
}

extension ReviewDay {
    var eventCount: Int { interruptions + approvals + answers + incidents }

    var utcLabel: String { Self.label(for: day) }

    static func label(for day: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = Date(timeIntervalSince1970: Double(day) * 86400)
        return String(format: "%d/%02d", calendar.component(.month, from: date), calendar.component(.day, from: date))
    }
}

extension PanelModel {
    func statisticsDays(_ range: Int) -> [ReviewDay] {
        let history = journal.state.displayedReview(at: now)
        return (0..<range).reversed().map { offset in
            let date = now - Double(offset * 86400)
            if demo && !conversations.isEmpty { return DemoData.statistics(date, offset) }
            return history.first { $0.day == ReviewDay.index(date) } ?? ReviewDay(date: date)
        }
    }
}

/// Hold the selected days still while paging. Live polling must not move a row
/// from one page to another while someone is reading it.
struct EventListing {
    static let size = 6
    private let all: [ReviewRow]
    private(set) var rows: [ReviewRow]
    private(set) var page = 1
    private(set) var kind: ReviewKind?
    let counts: [ReviewKind: Int]
    var total: Int { kind.flatMap { counts[$0] } ?? counts.values.reduce(0, +) }
    var pages: Int { max(1, (rows.count + Self.size - 1) / Self.size) }
    var visible: ArraySlice<ReviewRow> { rows.dropFirst((page - 1) * Self.size).prefix(Self.size) }

    init(days: [ReviewDay] = [], scope: EventScope = .distribution) {
        let list = days.reversed().flatMap { $0.rows(incidentsOnly: scope == .incidents) }
        all = list
        rows = list
        counts = list.reduce(into: [:]) { $0[$1.kind, default: 0] += $1.count }
    }

    mutating func select(_ value: ReviewKind?) {
        kind = value
        rows = value.map { filter in all.filter { $0.kind == filter } } ?? all
        page = 1
    }

    mutating func go(to number: Int) {
        page = min(pages, max(1, number))
    }
}

private extension ReviewKind {
    var title: String {
        switch self {
        case .interruption: "额度中断"
        case .approval: "等待审批"
        case .answer: "等待回答"
        case .disconnect: "连接断开"
        case .unknown: "状态未知"
        case .uncertain: "发送待确认"
        case .unverified: "核验不足"
        case .identityChanged: "身份变更"
        }
    }

    var detail: String {
        switch self {
        case .interruption: "本轮因可用额度不足而中断"
        case .approval: "Codex 等待操作审批"
        case .answer: "Codex 等待用户回答"
        case .disconnect: "守护暂时无法连接或读取会话"
        case .unknown: "无法确认会话的运行状态"
        case .uncertain: "尚未确认续跑消息是否生效"
        case .unverified: "续跑前未能完成安全核验"
        case .identityChanged: "账号、会话或运行设置发生变化"
        }
    }

    var color: Color {
        switch self {
        case .interruption: ChartInk.blue
        case .approval: ChartInk.violet
        case .answer: ChartInk.events[2][0]
        default: ChartInk.deep
        }
    }
}

struct StatisticsEvents: View {
    @ObservedObject var model: PanelModel
    let scope: EventScope
    let range: Int

    private var list: EventListing { model.eventListing }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("近 \(range) 天 · 共 \(list.total.formatted()) 次")
                    .font(.label(13)).foregroundStyle(Color.muted)
                Spacer()
                if list.counts.count > 1 {
                    Picker("事件类型", selection: Binding(get: { list.kind }, set: { model.eventListing.select($0) })) {
                        Text("全部类型").tag(nil as ReviewKind?)
                        ForEach(ReviewKind.allCases.filter { list.counts[$0] != nil }, id: \.self) { kind in
                            Text(kind.title + " · " + (list.counts[kind] ?? 0).formatted()).tag(Optional(kind))
                        }
                    }.labelsHidden().frame(width: 150).accessibilityIdentifier("events.filter")
                }
            }.frame(height: 24)
            if list.rows.isEmpty {
                Text("这段时间没有" + (scope == .incidents ? "异常事件" : "守护事件"))
                    .font(.label(14)).foregroundStyle(Color.muted)
                    .frame(maxWidth: .infinity, minHeight: 110)
                    .background(Color.sidebar, in: RoundedRectangle(cornerRadius: 14))
            } else {
                table
                footer
            }
        }
    }

    private var table: some View {
        let records = model.journal.state.records
        let labels = model.conversations.reduce(into: [String: String]()) { lookup, item in
            if let record = records[item.id] { lookup[record.reviewReference] = item.title }
        }
        return VStack(spacing: 0) {
            HStack(spacing: 14) {
                Text("时间 (UTC)").frame(width: 108, alignment: .leading)
                Text("事件").frame(width: 104, alignment: .leading)
                Text("说明与来源").frame(maxWidth: .infinity, alignment: .leading)
                Text("次数").frame(width: 56, alignment: .trailing)
            }.font(.label(12)).foregroundStyle(Color.caption).padding(.horizontal, 15).frame(height: 31)
                .background(Color.sidebar)
            ForEach(list.visible.indices, id: \.self) { index in
                let row = list.rows[index]
                if index != list.visible.startIndex { Divider().padding(.horizontal, 15) }
                eventRow(row, labels: labels)
            }
        }
        .frame(height: 31 + CGFloat(min(list.rows.count, EventListing.size)) * 48, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .modifier(Surface(radius: 14))
    }

    private func eventRow(_ row: ReviewRow, labels: [String: String]) -> some View {
        let date = ReviewDay.label(for: row.day)
        let time = row.event.map { event in
            let seconds = Int(event.time.timeIntervalSince1970) % 86400
            return " " + GuardRing.clock(seconds)
        } ?? ""
        let source = row.event.map { event in
            let title = labels[event.reference] ?? ("会话 " + event.reference.prefix(6))
            return (event.main ? "主窗口" : "独立窗口") + " · " + title
        } ?? "当日汇总 · 未保留逐条明细"
        return HStack(spacing: 14) {
            Text(verbatim: date + time).font(.figure(12)).frame(width: 108, alignment: .leading)
            HStack(spacing: 7) {
                Circle().fill(row.kind.color).frame(width: 7, height: 7)
                Text(row.kind.title).font(.heading(13))
            }.frame(width: 104, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.kind.detail).font(.label(13))
                Text(source).font(.label(11)).foregroundStyle(Color.caption).longTip(source)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Text(row.count.formatted()).font(.figure(14, .semibold)).frame(width: 56, alignment: .trailing)
        }
        .padding(.horizontal, 15).frame(height: 47).lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text("第 \(list.page) / \(list.pages) 页").font(.label(12)).foregroundStyle(Color.caption)
                .accessibilityIdentifier("events.page")
            Spacer()
            if list.pages > 2 { pageButton("首页", 1, disabled: list.page == 1) }
            pageButton("上一页", list.page - 1, disabled: list.page == 1)
            pageButton("下一页", list.page + 1, disabled: list.page == list.pages)
            if list.pages > 2 { pageButton("末页", list.pages, disabled: list.page == list.pages) }
        }
    }

    private func pageButton(_ title: String, _ page: Int, disabled: Bool) -> some View {
        Button { model.eventListing.go(to: page) } label: {
            Text(title).font(.label(12)).frame(minWidth: 40).padding(.horizontal, 9)
                .frame(height: 28).background(Color.subtle, in: Capsule()).contentShape(Capsule())
        }.buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.45 : 1)
    }
}

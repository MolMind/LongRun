import SwiftUI
import LongRunCore


private extension View {
    func tile(_ height: CGFloat, fill: AnyShapeStyle = AnyShapeStyle(Color.surface)) -> some View {
        padding(18).frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .topLeading)
            .background(fill, in: RoundedRectangle(cornerRadius: 25, style: .continuous))
    }
}

struct StatisticsPage: View {
    @ObservedObject var model: PanelModel
    @State private var range = 7
    @State private var showTime = false

    private var days: [ReviewDay] {
        let history = model.journal.state.review
        return (0..<range).reversed().map { offset in
            let date = model.now - Double(offset * 86400)
            if model.demo && !model.conversations.isEmpty { return DemoData.statistics(date, offset) }
            return history.first { $0.day == ReviewDay.index(date) } ?? ReviewDay(date: date)
        }
    }

    var body: some View {
        let series = days
        let total = series.reduce(into: GuardUsage()) { $0.add($1.usage ?? GuardUsage()) }
        let issues = series.map(\.incidents).reduce(0, +)
        GeometryReader { proxy in
            let compact = proxy.size.width < 900
            let gap: CGFloat = compact ? 10 : 14
            VStack(spacing: gap) {
                header
                ScrollView {
                    HStack(alignment: .top, spacing: gap) {
                        VStack(spacing: gap) {
                            HStack(spacing: gap) {
                                summary(
                                    "累计守护时长", duration(total.seconds), "clock", ChartInk.violet,
                                    series.map { $0.usage?.seconds ?? 0 }
                                )
                                summary(
                                    "异常事件", issues.formatted(), "exclamationmark.triangle",
                                    ChartInk.blue, series.map(\.incidents)
                                )
                                .longTip(
                                    "断连 \(total.disconnects) · 状态未知 \(total.unknown) · 发送待确认 \(series.map(\.uncertain).reduce(0,+))\n核验不足 \(series.map(\.unverified).reduce(0,+)) · 身份变更 \(series.map(\.identityChanged).reduce(0,+))"
                                )
                            }
                            HStack(spacing: gap) {
                                recent.tile(204)
                                ring(series, compact: compact).tile(204)
                            }
                            trends(series, total).tile(238)
                        }
                        VStack(spacing: gap) {
                            requests(series, total).tile(336 + gap)
                            recoveries(series).tile(238)
                        }.frame(width: proxy.size.width * 0.255)
                    }.padding(.bottom, 16)
                }.scrollIndicators(.hidden)
            }
        }.padding(.top, 37).font(.heading(15))
    }

    private var header: some View {
        HStack(spacing: 14) {
            Spacer()
            Text("UTC").font(.label(12)).foregroundStyle(Color.muted)
            HStack(spacing: 4) {
                ModeButton(title: "7 天", symbol: "calendar", selected: range == 7) { range = 7 }
                ModeButton(title: "14 天", symbol: "calendar", selected: range == 14) { range = 14 }
            }
        }.frame(height: 45)
    }

    private func summary(_ title: String, _ value: String, _ icon: String, _ color: Color, _ values: [Int]) -> some View
    {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(title); Spacer(); Image(systemName: icon).foregroundStyle(Color.caption)
            }
            Text(value).font(.figure(29, .semibold)).lineLimit(1).minimumScaleFactor(0.65)
            DailyStrip(
                values: values, labels: values.indices.map { "第 \($0 + 1) 天 · \(values[$0])" },
                colors: [color, color.opacity(0.58)], animate: !model.snapshot && values.contains { $0 > 0 }
            )
        }.tile(132)
    }

    private var recent: some View {
        let records = model.journal.state.records
        let tasks = model.conversations.sorted {
            (records[$0.id]?.granted ?? .distantPast) > (records[$1.id]?.granted ?? .distantPast)
        }
        let represented = Set(tasks.compactMap { records[$0.id]?.poolID })
        let active = model.journal.state.guards.values
            .filter { !represented.contains($0.poolID) }
            .sorted { $0.granted > $1.granted }
            .prefix(max(0, 3 - tasks.count))
        let history = days.reversed().filter { ($0.guardsStarted ?? 0) > 0 || ($0.guardsStopped ?? 0) > 0 }
            .prefix(max(0, 3 - tasks.count - active.count))
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("最近守护")
                Spacer()
            }
            if tasks.isEmpty && active.isEmpty && history.isEmpty { placeholder("暂无守护记录") }
            ForEach(tasks.prefix(3)) { item in
                Button {
                    model.push(.task(item.id))
                } label: {
                    HStack(spacing: 9) {
                        RoundedRectangle(cornerRadius: 3).fill(Color.ink.opacity(item.status.needsPerson ? 0.9 : 0.38))
                            .frame(width: 5, height: 30)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.label(13))
                            HStack(spacing: 5) {
                                Text(item.status.shortLabel)
                                Spacer(minLength: 0)
                                if let start = records[item.id]?.granted {
                                    if let meter = records[item.id]?.meter {
                                        Text(duration(meter.duration))
                                    } else {
                                        Text(start, format: .dateTime.month(.twoDigits).day().hour().minute())
                                            .environment(\.timeZone, TimeZone(secondsFromGMT: 0)!)
                                    }
                                }
                            }.font(.system(size: 11)).foregroundStyle(Color.caption)
                        }
                    }.lineLimit(1).frame(height: 40).contentShape(Rectangle())
                }.buttonStyle(.plain).longTip(item.title + " · " + item.status.label)
            }
            ForEach(Array(active)) { binding in
                if let pool = model.book.pool(binding.poolID) {
                    Button { model.openPoolEnvironment(pool.id) } label: {
                        recentRow(pool.name, detail: model.codexStatus(pool).label)
                    }.buttonStyle(.plain)
                }
            }
            ForEach(Array(history), id: \.day) { day in
                recentRow(dateLabel(day), detail: "启动 \(day.guardsStarted ?? 0) 次 · 停止 \(day.guardsStopped ?? 0) 次")
            }
        }
    }

    private func recentRow(_ title: String, detail: String) -> some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 3).fill(Color.ink.opacity(0.38)).frame(width: 5, height: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.label(13))
                Text(detail).font(.system(size: 11)).foregroundStyle(Color.caption)
            }
            Spacer(minLength: 0)
        }.lineLimit(1).frame(height: 40).contentShape(Rectangle())
    }

    private func ring(_ days: [ReviewDay], compact: Bool) -> some View {
        let counts = [days.map(\.interruptions), days.map(\.approvals), days.map(\.answers), days.map(\.incidents)]
            .map { $0.reduce(0, +) }
        let names = ["额度中断", "等待审批", "等待回答", "异常事件"]
        let sum = counts.reduce(0, +)
        return VStack(alignment: .leading) {
            Text("事件分布")
            HStack(spacing: compact ? 12 : 20) {
                EventRing(counts: counts, compact: compact, animate: !model.snapshot && sum > 0)
                    .longTip(zip(names, counts).map { "\($0): \($1) 次" }.joined(separator: "\n"))
                VStack(spacing: 12) {
                    ForEach(0..<4, id: \.self) { i in
                        HStack(spacing: 5) {
                            Circle().fill(
                                LinearGradient(colors: ChartInk.events[i], startPoint: .topLeading, endPoint: .bottomTrailing)
                            ).frame(width: 8)
                            Text(names[i]).font(.label(12))
                            Spacer(minLength: 0)
                            Text(counts[i].formatted()).font(.figure(13))
                        }.frame(height: 17).lineLimit(1)
                    }
                }
            }.frame(maxHeight: .infinity)
        }
    }

    private func trends(_ days: [ReviewDay], _ total: GuardUsage) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(showTime ? "每日守护时长" : "累计 Token")
                Spacer()
                HStack(spacing: 4) {
                    ModeButton(title: "Token", symbol: "number", selected: !showTime) { showTime = false }
                    ModeButton(title: "时长", symbol: "clock", selected: showTime) { showTime = true }
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(showTime ? duration(total.seconds) : total.tokens?.formatted() ?? "—").font(.figure(26, .semibold))
                let samples = days.filter { $0.usage?.tokens != nil }.count
                Text(showTime ? "按任务累加" : samples == 0 ? "尚无会话用量" : "Codex 估算 · \(samples) 天有回传")
                    .font(.label(12)).foregroundStyle(Color.caption)
            }
            bars(days, values: days.map { showTime ? $0.usage?.seconds : $0.usage?.tokens }, light: false)
        }
    }

    private func requests(_ days: [ReviewDay], _ total: GuardUsage) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("观测轮次"); Spacer(); Image(systemName: "waveform.path").accessibilityHidden(true)
            }
            Text(total.requests.formatted()).font(.figure(36, .semibold))
            bars(days, values: days.map { $0.usage?.requests ?? 0 }, light: true)
        }.foregroundStyle(Color.ink)
    }

    private func recoveries(_ days: [ReviewDay]) -> some View {
        let values = days.map(\.confirmed)
        return VStack(alignment: .leading, spacing: 12) {
            Text("已确认续跑")
            Text(values.reduce(0, +).formatted()).font(.figure(33, .semibold))
            Text("额度中断  \(days.map(\.interruptions).reduce(0,+)) 次").font(.label(12))
            GeometryReader { geo in
                let peak = CGFloat(max(1, values.max() ?? 0))
                let points = values.indices.map { i in
                    CGPoint(
                        x: geo.size.width * CGFloat(i) / CGFloat(values.count - 1),
                        y: geo.size.height * (1 - CGFloat(values[i]) / peak))
                }
                Path { path in
                    path.addLines(points)
                    path.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height))
                    path.addLine(to: CGPoint(x: 0, y: geo.size.height))
                }.fill(LinearGradient(colors: [ChartInk.violet.opacity(0.25), .clear], startPoint: .top, endPoint: .bottom))
                Path { $0.addLines(points) }.stroke(
                    LinearGradient(colors: ChartInk.bright, startPoint: .leading, endPoint: .trailing),
                    style: StrokeStyle(lineWidth: 2, lineJoin: .round)
                )
                ForEach(points.indices, id: \.self) { i in
                    Circle().fill(ChartInk.lilac).frame(width: 5, height: 5).position(points[i])
                        .longTip("\(dateLabel(days[i])) · 续跑 \(values[i]) 次")
                }
            }.padding(.top, 8)
            HStack {
                Text(dateLabel(days[0])); Spacer(); Text(dateLabel(days[days.count - 1]))
            }.font(.figure(11))
        }.foregroundStyle(Color.ink)
    }

    private func bars(_ days: [ReviewDay], values: [Int?], light: Bool) -> some View {
        let clean = values.map { $0 ?? 0 }
        let peak = CGFloat(max(1, clean.max() ?? 0))
        let labels = days.map { dateLabel($0) }
        return GeometryReader { geo in
            ZStack(alignment: .bottom) {
                HStack(alignment: .bottom, spacing: light ? 4 : 9) {
                    ForEach(clean.indices, id: \.self) { i in
                        let value = clean[i]
                        let width = min((geo.size.width - CGFloat(clean.count - 1) * (light ? 4 : 9)) / CGFloat(clean.count), 34)
                        ParticleBar(animate: !model.snapshot && value > 0)
                            .frame(width: width, height: max(3, geo.size.height * CGFloat(value) / peak), alignment: .bottom)
                            .longTip(labels[i] + " · " + (values[i] == nil ? "无记录" : light ? "\(value) 轮" : showTime ? duration(value) : "\(value.formatted()) Token"))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
    }

    private func dateLabel(_ day: ReviewDay) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = Date(timeIntervalSince1970: Double(day.day * 86400))
        return String(format: "%d/%02d", calendar.component(.month, from: date), calendar.component(.day, from: date))
    }

    private func duration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds) 秒" }
        if seconds < 3600 { return "\(seconds / 60) 分钟" }
        return "\(seconds / 3600) 小时 \(seconds / 60 % 60) 分"
    }

    private func placeholder(_ text: String) -> some View {
        Text(text).font(.label(13)).foregroundStyle(Color.caption).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

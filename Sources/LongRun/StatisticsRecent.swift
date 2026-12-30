import SwiftUI
import LongRunCore

extension PanelModel {
    /// Loaded Codex tabs can include old conversations that finished before
    /// this guard was granted. Those tabs have no measured interval.
    func recentGuardTasks(since firstDay: Int) -> [Conversation] {
        let records = journal.state.records
        return conversations.compactMap { item -> (task: Conversation, recent: Date, key: String)? in
            let id = item.id
            guard let record = records[id] else { return nil }
            var task = item
            if !demo { task.status = record.status }
            let recent = max(task.recent, record.runningSince ?? record.meter?.lastActive ?? record.granted)
            guard task.status.timed || ((record.meter?.duration ?? 0) > 0 && ReviewDay.index(recent) >= firstDay)
            else { return nil }
            return (task, recent, id)
        }.sorted { a, b in
            if a.task.status.timed != b.task.status.timed { return a.task.status.timed }
            return a.recent == b.recent ? a.key < b.key : a.recent > b.recent
        }.map(\.task)
    }
}

struct StatisticsRecent: View {
    @ObservedObject var model: PanelModel
    let days: [ReviewDay]

    var body: some View {
        let state = model.journal.state
        let tasks = model.recentGuardTasks(since: days.first?.day ?? ReviewDay.index(model.now))
        let represented = Set(tasks.compactMap { state.records[$0.id]?.poolID })
        let active = state.guards.values
            .filter { !represented.contains($0.poolID) && model.book.pool($0.poolID) != nil }
            .sorted { $0.granted > $1.granted }
            .prefix(max(0, 3 - tasks.count))
        VStack(alignment: .leading, spacing: 9) {
            Text("最近守护")
            ForEach(tasks.prefix(3)) { item in
                if let record = state.records[item.id] {
                    Button { model.push(.task(item.id)) } label: {
                        row(item.title, detail: item.status.shortLabel, color: item.status.sessionColor) {
                            if item.status.timed && !model.snapshot {
                                TimelineView(.periodic(from: .now, by: 1)) { _ in
                                    clock(record, at: model.grantTime)
                                }
                            } else {
                                clock(record, at: model.now)
                            }
                        }
                    }.buttonStyle(.plain).longTip(item.title + " · " + item.status.label)
                }
            }
            ForEach(Array(active)) { binding in
                if let pool = model.book.pool(binding.poolID) {
                    let status = model.codexStatus(pool)
                    Button { model.openPoolEnvironment(pool.id) } label: {
                        row(pool.name, detail: status.label, color: status.sessionColor) {
                            GuardElapsedTime(model: model, granted: binding.granted, size: 11, status: status)
                        }
                    }.buttonStyle(.plain)
                }
            }
            if tasks.isEmpty && active.isEmpty {
                let history = days.reversed().filter { ($0.guardsStarted ?? 0) > 0 || ($0.guardsStopped ?? 0) > 0 }
                if history.isEmpty {
                    Text("暂无守护记录").font(.label(13)).foregroundStyle(Color.caption)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                ForEach(history.prefix(3), id: \.day) { day in
                    row(day.utcLabel + " · 当日累计", detail: "启动 \(day.guardsStarted ?? 0) 次 · 停止 \(day.guardsStopped ?? 0) 次",
                        color: .caption) {
                        if let seconds = day.usage?.seconds, seconds > 0 { Text(verbatim: GuardRing.clock(seconds)) }
                    }
                }
            }
        }
    }

    private func clock(_ record: GuardRecord, at date: Date) -> some View {
        let seconds = model.demo ? GuardElapsedTime.seconds(since: record.granted, at: date) : record.displayedDuration(at: date)
        return Text(verbatim: seconds > 0 ? GuardRing.clock(seconds) : "计时中")
            .font(.figure(11, .medium)).monospacedDigit()
    }

    private func row<Time: View>(_ title: String, detail: String, color: Color, @ViewBuilder time: () -> Time) -> some View {
        HStack(spacing: 9) {
            RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 5, height: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.label(13))
                HStack(spacing: 5) {
                    Text(detail)
                    Spacer(minLength: 0)
                    time().fixedSize()
                }.font(.system(size: 11)).foregroundStyle(Color.caption)
            }
        }.lineLimit(1).frame(height: 40).contentShape(Rectangle())
    }
}

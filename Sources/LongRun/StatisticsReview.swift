import Foundation
import LongRunCore

extension PanelReview {
    static func checkStatistics() throws {
        let demo = try PanelModel(demo: true, snapshot: true)
        demo.load(.attention)
        let days = demo.statisticsDays(14)
        var events = EventListing(days: days, scope: .distribution)
        let issues = EventListing(days: days, scope: .incidents)
        guard events.total == days.reduce(0, { $0 + $1.eventCount }),
              issues.total == days.reduce(0, { $0 + $1.incidents }),
              issues.rows.allSatisfy({ $0.kind.incident })
        else { throw Failure("event counts do not match cards") }
        var seen = [ReviewRow]()
        for page in 1...events.pages {
            events.go(to: page)
            seen.append(contentsOf: events.visible)
        }
        guard seen == events.rows, events.visible.count <= EventListing.size else { throw Failure("event page boundary") }
        events.select(.disconnect)
        guard events.page == 1, events.total == days.compactMap({ $0.usage?.disconnects }).reduce(0, +),
            events.rows.allSatisfy({ $0.kind == .disconnect }) else { throw Failure("incident type filter") }
        events.go(to: 100_000)
        guard events.page == events.pages else { throw Failure("event page clamping") }
        events.select(nil)
        guard events.page == 1, events.rows == seen else { throw Failure("reset event filter") }
        demo.push(.events(.distribution, 14))
        guard !demo.allowsOptionalUpdateCard else { throw Failure("update card obscures event list") }
        demo.home()
        guard demo.allowsOptionalUpdateCard else { throw Failure("update card not restored after event list") }
        demo.load(.empty)
        guard demo.recentGuardTasks(since: ReviewDay.index(demo.now) - 6).isEmpty else { throw Failure("empty recent guards") }
        let now = Date()
        let state = demo.journal
        for index in 0..<8 {
            let target = Target(environment: .daily, host: "local", account: "primary", workspace: "project", thread: String(index))
            let running = index < 2
            let sample = Observation(target: target, turn: "first", activity: running ? .running : .ended,
                                     time: now - 9, completedAt: running ? nil : now - 3600)
            try state.update { draft in
                draft.grant(target, at: running ? now - 40 : now - 11)
                draft.records[target.id]?.observe(sample)
                draft.measure(sample, previous: .observing, created: now - 7200, queried: true, total: 300, source: .index)
            }
            demo.conversations.append(Conversation(target: target, title: String(index), status: running ? .running : .ended,
                                                   recent: now - Double(index)))
        }
        let tasks = demo.recentGuardTasks(since: ReviewDay.index(now) - 6)
        guard tasks.map(\.title) == ["0", "1"],
              tasks.allSatisfy({ state.state.records[$0.id]?.displayedDuration(at: now) == 40 })
        else { throw Failure("old zero-duration tabs displaced running guards") }
        print("PASS statistics totals, event filtering, pagination boundaries and recent guard time")
    }
}

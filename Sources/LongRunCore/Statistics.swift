import Foundation

package struct GuardUsage: Codable, Equatable, Sendable {
    package var seconds = 0
    package var requests = 0
    package var tokens: Int?
    package var disconnects = 0
    package var unknown = 0

    package init() {}
    package mutating func add(_ other: Self) {
        seconds += other.seconds
        requests += other.requests
        disconnects += other.disconnects
        unknown += other.unknown
        if let value = other.tokens { tokens = (tokens ?? 0) + value }
    }
}

package struct UsageCursor: Codable, Equatable, Sendable {
    package var duration = 0
    var fractionalSecond: TimeInterval?
    var checkpoint: Date
    var turn: String
    var highWater: Int?
    package var lastQuery: Date?
    package var finished = false

    package func queryPriority(for sample: Observation, at now: Date) -> Date? {
        if finished && turn == sample.turn { return nil }
        let last = lastQuery ?? .distantPast
        return now.timeIntervalSince(last) >= 60 ? last : nil
    }

    mutating func measureTurn(_ sample: Observation, ended: Bool, queried: Bool, total: Int?,
                              countFromZero: Bool, countFirstTurn: Bool) -> GuardUsage {
        var delta = GuardUsage()
        let changed = turn != sample.turn
        if changed {
            if !turn.isEmpty || countFirstTurn { delta.requests = 1 }
            turn = sample.turn
        }
        if !ended || changed { finished = false }
        if queried {
            lastQuery = sample.time
            if let total, total >= 0, total <= 1_000_000_000_000 {
                let baseline = highWater ?? (countFromZero ? 0 : total)
                if total >= baseline {
                    if highWater != nil || countFromZero { delta.tokens = total - baseline }
                    highWater = total
                    finished = ended
                }
            }
        }
        return delta
    }
}

package struct SavedWindowUsage: Sendable {
    package let target: Target
    package let days: [Int: GuardUsage]
    package let checkpoint: Date
    package let turn: String
    package let tokens: Int?

    package init(target: Target, days: [Int: GuardUsage], checkpoint: Date, turn: String, tokens: Int?) {
        self.target = target
        self.days = days
        self.checkpoint = checkpoint
        self.turn = turn
        self.tokens = tokens
    }
}

extension GuardStatus {
    package var timed: Bool {
        switch self {
        case .ended, .cancelled, .completed, .changed, .disconnected, .unknown: false
        default: true
        }
    }
}

extension GuardRecord {
    static let observationLimit: TimeInterval = 90

    /// Preview the uncommitted interval without writing a sample every second.
    package func displayedDuration(at date: Date) -> Int {
        let seconds = meter?.duration ?? 0
        guard status.timed, meter != nil || status == .observing else { return seconds }
        let delta = date.timeIntervalSince(meter?.checkpoint ?? granted)
        guard (0...Self.observationLimit).contains(delta) else { return seconds }
        return seconds + Int(delta + (meter?.fractionalSecond ?? 0))
    }
}

extension ReviewDay {
    package init(date: Date) { self.init(day: Self.index(date)) }
    package static func index(_ date: Date) -> Int { Int(floor(date.timeIntervalSince1970 / 86400)) }
    package var incidents: Int {
        uncertain + unverified + identityChanged + (usage?.disconnects ?? 0) + (usage?.unknown ?? 0)
    }
}

extension WatchState {
    package var needsWindowHistoryImport: Bool { importedWindowHistory != true }
    package var canImportWindowHistory: Bool {
        needsWindowHistoryImport && (windowUsage?.isEmpty ?? true)
            && !review.contains { ($0.usage?.requests ?? 0) > 0 || $0.usage?.tokens != nil }
    }

    package mutating func importWindowHistory(_ samples: [SavedWindowUsage]) {
        defer { importedWindowHistory = true }
        guard canImportWindowHistory else { return }
        for sample in samples {
            let id = sample.target.windowUsageID
            guard windowUsage?[id] == nil else { continue }
            for (day, delta) in sample.days {
                updateDay(day) { entry in
                    var usage = entry.usage ?? GuardUsage()
                    usage.add(delta)
                    entry.usage = usage
                }
            }
            let cursor = UsageCursor(checkpoint: sample.checkpoint, turn: sample.turn, highWater: sample.tokens)
            rememberWindowUsage(cursor, for: id)
            for record in records.values where record.target.windowUsageID == id {
                var meter = record.meter ?? UsageCursor(checkpoint: record.granted, turn: "")
                meter.turn = cursor.turn
                meter.highWater = cursor.highWater
                records[record.target.id]?.meter = meter
            }
        }
    }

    package var usageCursors: [String: UsageCursor] {
        (windowUsage ?? [:]).merging(records.compactMapValues(\.meter)) { _, guarded in guarded }
    }

    mutating func rememberWindowUsage(_ sample: UsageCursor, for id: String) {
        if windowUsage == nil { windowUsage = [:] }
        var cursor = sample
        cursor.duration = 0
        cursor.fractionalSecond = nil
        windowUsage?[id] = cursor
    }

    /// Owned windows can contribute usage without becoming guarded conversations.
    package mutating func measureWindow(_ sample: Observation, launched: Date, created: Date,
                                       queried: Bool, total: Int?) {
        let target = sample.target
        let key = target.windowUsageID
        let previous = windowUsage?[key]
        guard case .isolated = target.environment, target.identified, records[target.id] == nil,
            !sample.turn.isEmpty, sample.activity != .offline, sample.time >= launched,
            previous != nil || created >= launched.addingTimeInterval(-1)
        else { return }
        var cursor = previous ?? UsageCursor(checkpoint: launched, turn: "")
        guard sample.time >= cursor.checkpoint, queried || cursor.turn != sample.turn else { return }
        cursor.checkpoint = sample.time
        let ended = sample.activity == .ended || sample.activity == .stopped
        let recent = ReviewDay.index(created) > ReviewDay.index(sample.time) - 14
        let delta = cursor.measureTurn(sample, ended: ended, queried: queried, total: total,
                                       countFromZero: recent, countFirstTurn: recent)
        addUsage(delta, at: sample.time)
        rememberWindowUsage(cursor, for: key)
    }

    private mutating func addUsage(_ delta: GuardUsage, at date: Date) {
        guard delta != GuardUsage() else { return }
        updateDay(ReviewDay.index(date)) { value in
            var usage = value.usage ?? GuardUsage()
            usage.add(delta)
            value.usage = usage
        }
    }

    mutating func updateDay(_ index: Int, _ change: (inout ReviewDay) -> Void) {
        if let i = review.lastIndex(where: { $0.day == index }) {
            change(&review[i])
        } else {
            var value = ReviewDay(day: index)
            change(&value)
            review.insert(value, at: review.firstIndex { $0.day > index } ?? review.count)
        }
    }

    private mutating func addDuration(_ cursor: inout UsageCursor, until end: Date) {
        let elapsed = end.timeIntervalSince(cursor.checkpoint)
        guard elapsed > 0, elapsed <= GuardRecord.observationLimit else { return }
        let total = elapsed + (cursor.fractionalSecond ?? 0)
        let seconds = Int(total)
        let day = ReviewDay.index(end)
        let midnight = Date(timeIntervalSince1970: Double(day) * 86400)
        let prior = min(seconds, max(0, Int(midnight.timeIntervalSince(cursor.checkpoint) + (cursor.fractionalSecond ?? 0))))
        cursor.duration += seconds
        cursor.fractionalSecond = total - Double(seconds)
        cursor.checkpoint = end
        for (index, amount) in [(day - 1, prior), (day, seconds - prior)] where amount > 0 {
            updateDay(index) { value in
                var usage = value.usage ?? GuardUsage()
                usage.seconds += amount
                value.usage = usage
            }
        }
    }

    // A paused window may disappear between minute checkpoints. Only settle
    // through the most recent successful observation, never through the outage.
    mutating func finishSample(_ id: String) {
        guard let record = records[id], record.status.timed, let end = record.lastObservation,
            var cursor = record.meter, end > cursor.checkpoint else { return }
        addDuration(&cursor, until: end)
        records[id]?.meter = cursor
    }

    // Checkpoint at minute intervals, on transitions and when a usage sample arrives.
    // Never extrapolate through sleep, loss of contact or an application restart.
    package mutating func measure(
        _ sample: Observation, previous: GuardStatus, created: Date,
        queried: Bool, total: Int?
    ) {
        let id = sample.target.id
        guard let record = records[id], record.status != .changed, !sample.turn.isEmpty else { return }
        let now = sample.time
        let start = previous == .observing ? min(now, record.granted) : now
        var cursor = record.meter ?? UsageCursor(checkpoint: start, turn: "")
        let elapsed = now.timeIntervalSince(cursor.checkpoint)
        guard elapsed >= 0 else { return }
        let changed = cursor.turn != sample.turn
        let ended = [.ended, .cancelled, .completed].contains(record.status)
        guard changed || queried || previous != record.status || (previous.timed && elapsed >= 60) else { return }
        if previous.timed && elapsed > 0 && elapsed <= GuardRecord.observationLimit {
            let end = ended ? min(now, sample.completedAt ?? now) : now
            addDuration(&cursor, until: sample.activity == .offline ? record.lastObservation ?? cursor.checkpoint : end)
        }
        cursor.checkpoint = now
        // Older conversations can include usage from before tracking began.
        let began = record.poolID.flatMap { guards[$0]?.granted } ?? record.granted
        let delta = cursor.measureTurn(sample, ended: ended, queried: queried, total: total,
            countFromZero: created >= began - 15,
            countFirstTurn: created >= began - 15 || (sample.completedAt ?? (ended ? .distantPast : now)) >= began)
        addUsage(delta, at: now)
        records[id]?.meter = cursor
    }
}

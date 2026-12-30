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

package enum UsageSource: String, Codable, Sendable { case index, estimate }

package struct UsageCursor: Codable, Equatable, Sendable {
    package var duration = 0
    package var lastActive: Date?
    var fractionalSecond: TimeInterval?
    var checkpoint: Date
    var turn: String
    var highWater: Int?
    package var source: UsageSource?
    private(set) var queriedEnd: Bool?
    private(set) var missingIndexSince: Date?
    package var lastQuery: Date?
    package var finished = false

    package func queryPriority(for sample: Observation, at now: Date) -> Date? {
        let closed = sample.activity == .ended || sample.activity == .stopped || sample.activity == .priorAuthorizationFailure
            || sample.activity == .authorizationFailure
        if turn != sample.turn { return .distantPast }
        if finished && closed { return nil }
        if queriedEnd == nil && highWater == nil { return .distantPast }
        if closed && queriedEnd == false { return .distantPast }
        let last = lastQuery ?? .distantPast
        let interval: TimeInterval = !closed && source == .index ? 15 : 60
        return now.timeIntervalSince(last) >= interval ? last : nil
    }

    package func permitsEstimate(at now: Date) -> Bool {
        source != .index || missingIndexSince.map { now.timeIntervalSince($0) >= 60 } == true
    }

    mutating func measureTurn(_ sample: Observation, ended: Bool, queried: Bool, total: Int?,
                              countFromZero: Bool, countFirstTurn: Bool, source: UsageSource) -> GuardUsage {
        var delta = GuardUsage()
        let changed = turn != sample.turn
        if changed {
            if !turn.isEmpty || countFirstTurn { delta.requests = 1 }
            turn = sample.turn
            lastQuery = nil
            queriedEnd = nil
        }
        if !ended || changed {
            finished = false
            if !ended { queriedEnd = false }
        }
        if queried {
            // The local index may be committed just after a terminal turn.
            // Recheck once before retiring its cursor.
            let settled = ended && (source != .index || queriedEnd == true)
            lastQuery = sample.time
            queriedEnd = ended
            if self.source == .index && total == nil {
                missingIndexSince = missingIndexSince ?? sample.time
            } else {
                missingIndexSince = nil
            }
            if let total, total >= 0, total <= 1_000_000_000_000 {
                // Account estimates and the local counter can use different
                // scopes. Never subtract one from the other on migration.
                if highWater != nil && (self.source ?? .estimate) != source {
                    self.source = source
                    highWater = total
                    finished = settled
                    return delta
                }
                let baseline = highWater ?? (countFromZero ? 0 : total)
                if total >= baseline {
                    if highWater != nil || countFromZero { delta.tokens = total - baseline }
                    self.source = source
                    highWater = total
                    finished = settled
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
        ReviewKind.allCases.filter(\.incident).reduce(0) { $0 + count($1) }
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
            let cursor = UsageCursor(checkpoint: sample.checkpoint, turn: sample.turn, highWater: sample.tokens, source: .index)
            rememberWindowUsage(cursor, for: id)
            for record in records.values where record.target.windowUsageID == id {
                var meter = record.meter ?? UsageCursor(checkpoint: record.granted, turn: "")
                meter.turn = cursor.turn
                meter.highWater = cursor.highWater
                meter.source = cursor.source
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
        cursor.lastActive = nil
        cursor.fractionalSecond = nil
        windowUsage?[id] = cursor
    }

    /// Owned windows can contribute usage without becoming guarded conversations.
    package mutating func measureWindow(_ sample: Observation, launched: Date, created: Date,
                                       queried: Bool, total: Int?, source: UsageSource = .estimate) {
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
                                       countFromZero: recent, countFirstTurn: recent, source: source)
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
        cursor.lastActive = end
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

    /// Split the still-open interval at midnight exactly like the next durable
    /// checkpoint. A dashboard refresh never advances a persisted cursor.
    package func displayedReview(at now: Date) -> [ReviewDay] {
        var preview = self
        for record in records.values where record.status.timed {
            guard var cursor = record.meter else { continue }
            preview.addDuration(&cursor, until: now)
        }
        return preview.review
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
        queried: Bool, total: Int?, source: UsageSource = .estimate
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
        let newThread = created.timeIntervalSince1970 >= floor(began.timeIntervalSince1970)
        let delta = cursor.measureTurn(sample, ended: ended, queried: queried, total: total,
            countFromZero: newThread,
            countFirstTurn: newThread || (sample.completedAt ?? (ended ? .distantPast : now)) >= began,
            source: source)
        addUsage(delta, at: now)
        records[id]?.meter = cursor
    }
}

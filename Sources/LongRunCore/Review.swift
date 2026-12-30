import Foundation

/// A rolling, local two-week audit. It contains counts and transitions, never user
/// input, thread identifiers, account details, process arguments or model output.
package struct ReviewDay: Codable, Sendable, Equatable {
    package let day: Int
    package var usage: GuardUsage?
    package var guardsStarted: Int?
    package var guardsStopped: Int?
    package var interruptions = 0
    package var intents = 0
    package var confirmed = 0
    package var otherContinuations = 0
    package var withdrawn = 0
    package var uncertain = 0
    package var unverified = 0
    package var approvals = 0
    package var answers = 0
    package var identityChanged = 0
    package var duplicateIntents = 0
    package var confirmationSeconds: [Int] = []
    package var events: [ReviewEvent]?

    // Keep the guard journal bounded even when many sessions flap at once.
    static let eventLimit = 1024

    private mutating func record(_ kind: ReviewKind, for record: GuardRecord, at time: Date) {
        switch kind {
        case .interruption: interruptions += 1
        case .disconnect, .unknown:
            var value = usage ?? GuardUsage()
            if kind == .disconnect { value.disconnects += 1 } else { value.unknown += 1 }
            usage = value
        case .uncertain: uncertain += 1
        case .unverified: unverified += 1
        case .approval: approvals += 1
        case .answer: answers += 1
        case .identityChanged: identityChanged += 1
        }
        if events == nil { events = [] }
        if events?.count == Self.eventLimit { events?.removeFirst() }
        events?.append(ReviewEvent(time: time, kind: kind, main: record.target.environment == .daily,
                                   reference: record.reviewReference))
    }

    mutating func include(before: GuardRecord?, after: GuardRecord?, at time: Date) {
        guard let after else {
            if before?.failure != nil { withdrawn += 1 }
            return
        }
        let old = before?.failure
        let new = after.failure
        if new != nil && old?.turn != new?.turn { record(.interruption, for: after, at: time) }
        if let intent = new?.intent, old?.intent != intent {
            intents += 1
            if old?.turn == new?.turn && old?.intent != nil { duplicateIntents += 1 }
        }
        if let stamp = after.lastConfirmed, stamp != before?.lastConfirmed {
            confirmed += 1
            if let ready = old?.firstAvailable, stamp >= ready {
                confirmationSeconds.append(Int(stamp.timeIntervalSince(ready)))
            }
        } else if let old, old.turn != new?.turn {
            switch after.status {
            case .running, .activeUnverified, .ended, .completed, .resting, .waiting: otherContinuations += 1
            case .cancelled: withdrawn += 1
            default: break
            }
        }
        guard before?.status != after.status else { return }
        switch after.status {
        case .disconnected:
            // Migrated records begin disconnected until the new host confirms
            // them. An already closed tab can also unload normally.
            guard let before, ![.ended, .completed, .cancelled].contains(before.status) else { return }
            record(.disconnect, for: after, at: time)
        case .unknown: record(.unknown, for: after, at: time)
        case .uncertain: record(.uncertain, for: after, at: time)
        case .missingProof: record(.unverified, for: after, at: time)
        case .approval: record(.approval, for: after, at: time)
        case .answer: record(.answer, for: after, at: time)
        case .changed: record(.identityChanged, for: after, at: time)
        default: break
        }
    }
}

extension WatchState {
    mutating func recordChanges(from old: WatchState, at now: Date) {
        let day = ReviewDay.index(now)
        review.removeAll { $0.day <= day - 14 }
        windowUsage = windowUsage?.filter { ReviewDay.index($0.value.checkpoint) > day - 14 }
        let started = guards.keys.filter { old.guards[$0] == nil }.count
        let stopped = old.guards.keys.filter { guards[$0] == nil }.count
        let after = records
        let changed = Set(old.records.keys).union(after.keys).filter { old.records[$0] != after[$0] }
        guard started > 0 || stopped > 0 || !changed.isEmpty else { return }
        updateDay(day) { today in
            if started > 0 { today.guardsStarted = (today.guardsStarted ?? 0) + started }
            if stopped > 0 { today.guardsStopped = (today.guardsStopped ?? 0) + stopped }
            for id in changed.sorted() { today.include(before: old.records[id], after: after[id], at: now) }
        }
    }
}

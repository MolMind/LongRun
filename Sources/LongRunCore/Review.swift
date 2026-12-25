import Foundation

/// A rolling, local two-week audit. It contains counts and intervals, never user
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

    mutating func include(before: GuardRecord?, after: GuardRecord?) {
        guard let after else {
            if before?.failure != nil { withdrawn += 1 }
            return
        }
        let old = before?.failure
        let new = after.failure
        if new != nil && old?.turn != new?.turn { interruptions += 1 }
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
        case .disconnected, .unknown:
            var value = usage ?? GuardUsage()
            if after.status == .disconnected { value.disconnects += 1 } else { value.unknown += 1 }
            usage = value
        case .uncertain: uncertain += 1
        case .missingProof: unverified += 1
        case .approval: approvals += 1
        case .answer: answers += 1
        case .changed: identityChanged += 1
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
            for id in changed { today.include(before: old.records[id], after: after[id]) }
        }
    }
}

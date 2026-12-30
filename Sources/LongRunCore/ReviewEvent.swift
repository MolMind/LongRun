import Foundation

package enum ReviewKind: String, CaseIterable, Codable, Sendable {
    case interruption, approval, answer
    case disconnect, unknown, uncertain, unverified, identityChanged

    package var incident: Bool {
        switch self {
        case .interruption, .approval, .answer: false
        default: true
        }
    }
}

/// The reference identifies one grant only. Labels are resolved in memory while
/// that grant exists. Never copy a conversation title, path or account into history.
package struct ReviewEvent: Codable, Equatable, Sendable {
    package let time: Date
    package let kind: ReviewKind
    package let main: Bool
    package let reference: String

    package init(time: Date, kind: ReviewKind, main: Bool, reference: String) {
        self.time = time
        self.kind = kind
        self.main = main
        self.reference = reference
    }
}

extension GuardRecord {
    package var reviewReference: String {
        // A verified handoff renews the authorization but preserves the
        // original grant time, workspace and thread.
        let start = String(granted.timeIntervalSinceReferenceDate.bitPattern)
        return String(PrivateFiles.fingerprint("review", start, target.workspace, target.thread).prefix(16))
    }
}

package struct ReviewRow: Sendable, Equatable {
    package let day: Int
    package let kind: ReviewKind
    package let event: ReviewEvent?
    package let count: Int
}

extension ReviewDay {
    package func count(_ kind: ReviewKind) -> Int {
        switch kind {
        case .interruption: interruptions
        case .approval: approvals
        case .answer: answers
        case .disconnect: usage?.disconnects ?? 0
        case .unknown: usage?.unknown ?? 0
        case .uncertain: uncertain
        case .unverified: unverified
        case .identityChanged: identityChanged
        }
    }

    /// Old journals and days that exceeded the detail limit still have exact
    /// daily totals. Show only the difference, never manufacture timestamps.
    package func rows(incidentsOnly: Bool) -> [ReviewRow] {
        let kinds = ReviewKind.allCases.filter { !incidentsOnly || $0.incident }
        var remaining = Dictionary(uniqueKeysWithValues: kinds.map { ($0, count($0)) })
        var rows = [ReviewRow]()
        for event in (events ?? []).reversed() where remaining[event.kind, default: 0] > 0 {
            rows.append(ReviewRow(day: day, kind: event.kind, event: event, count: 1))
            remaining[event.kind, default: 0] -= 1
        }
        for kind in kinds where remaining[kind, default: 0] > 0 {
            rows.append(ReviewRow(day: day, kind: kind, event: nil, count: remaining[kind, default: 0]))
        }
        return rows
    }
}

import Foundation

package struct QuotaWindow: Codable, Equatable, Sendable, Identifiable {
    package let id: String
    package let minutes: Int?
    package let remaining: Double
    package let reset: Date?
    package let category: String?

    package init(id: String, minutes: Int?, remaining: Double, reset: Date?, category: String? = nil) {
        self.id = id
        self.minutes = minutes
        self.remaining = remaining
        self.reset = reset
        self.category = category
    }

    package var title: String {
        if let category { return minutes == nil ? category : category + " · " + duration }
        return duration
    }

    private var duration: String {
        guard let minutes, minutes > 0 else { return "额度窗口" }
        if minutes == 10080 { return "周额度" }
        if minutes % 1440 == 0 { return "\(minutes / 1440) 天额度" }
        if minutes % 60 == 0 { return "\(minutes / 60) 小时额度" }
        return "\(minutes) 分钟额度"
    }
}

package struct Reading: Codable, Equatable, Sendable {
    package let account: String
    package let checked: Date
    package let windows: [QuotaWindow]
    package let allowed: Bool?
    package let shared: Bool
    package let plan: String?
    package let subscriptionUntil: Date?
    package let resetCredits: Int?

    package init(account: String, checked: Date, windows: [QuotaWindow], allowed: Bool?, shared: Bool = false,
                 resetCredits: Int? = nil, plan: String? = nil, subscriptionUntil: Date? = nil) {
        self.account = account
        self.checked = checked
        self.windows = windows
        self.allowed = allowed
        self.shared = shared
        self.resetCredits = resetCredits
        self.plan = plan
        self.subscriptionUntil = subscriptionUntil
    }

    package var limiting: QuotaWindow? {
        windows.min {
            if $0.remaining != $1.remaining { return $0.remaining < $1.remaining }
            return ($0.reset ?? .distantFuture) > ($1.reset ?? .distantFuture)
        }
    }

    /// An exhausted account still has a known balance, even when access is blocked.
    package var confirmedRemaining: Double? {
        guard let value = limiting?.remaining, value == 0 || allowed == true else { return nil }
        return value
    }

    package var lowForGuard: Bool { (limiting?.remaining ?? 100) <= 2 }

    package var nextCheck: Date? {
        let blocked = windows.filter { $0.remaining == 0 }
        guard !blocked.contains(where: { $0.reset == nil }) else { return nil }
        return blocked.compactMap(\.reset).max()
    }

    package func fresh(at now: Date) -> Bool {
        !windows.isEmpty && Set(windows.map(\.id)).count == windows.count
            && (0...300).contains(now.timeIntervalSince(checked))
            && windows.allSatisfy { (0...100).contains($0.remaining) && ($0.reset ?? .distantFuture) > now }
    }

    package func usable(at now: Date, for expected: String) -> Bool {
        !expected.isEmpty && account == expected && allowed == true && fresh(at: now)
            && windows.allSatisfy { $0.remaining > 0 }
    }
}

package struct UsageHistory: Codable, Equatable, Sendable {
    package private(set) var samples: [Reading] = []
    package init() {}
    package var last: Reading? { samples.last }

    package mutating func append(_ reading: Reading) {
        if let previous = last {
            if previous.account != reading.account {
                samples.removeAll()
            } else if reading.checked < previous.checked {
                return
            } else if reading.checked == previous.checked {
                samples.removeLast()
            }
        }
        samples.append(reading)
        samples = Array(samples.suffix(96))
    }

    /// Minimum reliable time to depletion across the same reset windows.
    package func estimate(at now: Date) -> TimeInterval? {
        guard let current = last, current.usable(at: now, for: current.account), !current.shared else { return nil }
        let recent = samples.suffix(while: { current.checked.timeIntervalSince($0.checked) <= 3600 })
        guard recent.count >= 3, let first = recent.first,
            current.checked.timeIntervalSince(first.checked) >= 600,
            recent.allSatisfy({
                !$0.shared && $0.allowed == true && $0.fresh(at: $0.checked)
                    && $0.account == current.account && $0.windows.count == current.windows.count
            })
        else { return nil }
        var estimates = [TimeInterval]()
        for window in current.windows {
            guard let reset = window.reset else { return nil }
            let points = recent.compactMap { sample in
                sample.windows.first { $0.id == window.id && $0.minutes == window.minutes && $0.reset == reset }?
                    .remaining
            }
            guard points.count == recent.count, let initial = points.first,
                zip(points, points.dropFirst()).allSatisfy({ $0 >= $1 })
            else { return nil }
            let consumed = initial - window.remaining
            if consumed < 1 { continue }
            let seconds = window.remaining * current.checked.timeIntervalSince(first.checked) / consumed
            if seconds < reset.timeIntervalSince(current.checked) { estimates.append(seconds) }
        }
        return estimates.min()
    }
}

package struct Profile: Codable, Equatable, Identifiable, Sendable {
    /// Older profiles and ordinary isolated ChatGPT logins omit this field.
    package enum Source: String, Codable, Sendable { case linkedCodex, apiKey, cockpit }
    package var source: Source?
    /// Harness identifier used for provider-specific account artwork. Older records default to Codex.
    package var harness: String?
    package var emailDigest: String?
    package var email: String?
    package var cockpitSubscription: Subscription?

    /// Older imports used a truncated email as the account name.
    package mutating func updateContact(_ address: String?, nickname: String? = nil) {
        guard let address, address.count <= 254, address.rangeOfCharacter(from: .controlCharacters) == nil,
              let at = address.lastIndex(of: "@"), at > address.startIndex, address.index(after: at) < address.endIndex,
              emailDigest == PrivateFiles.fingerprint(address.lowercased()) else { return }
        if name == String(address.prefix(32)) || name == String(address.prefix(while: { $0 != "@" }).prefix(32))
            || (email == nil && name == nickname) {
            name = address
        }
        email = address
    }
    package var cockpitSnapshot: Snapshot?
    package struct Snapshot: Codable, Equatable, Sendable {
        package let at: Date
        package let short: Int?
        package let weekly: Int?
        package init(at: Date, short: Int?, weekly: Int?) {
            self.at = at
            self.short = short
            self.weekly = weekly
        }
    }

    package let id: UUID
    package let owner: String
    package let account: String
    package var name: String
    package var displayName: String {
        guard let email = email?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty else { return name }
        return email
    }
    package var poolID: UUID?
    package var history: UsageHistory
    package var openLoginOnExpiry: Bool?
    package var needsLogin: Bool
    package var readFailed: Bool
    /// Only an explicit authentication rejection of a controlled guard sets
    /// this marker. A failed quota read or another signed-in user cannot.
    package var guardLoginExpiredAt: Date?

    package var guardLoginExpired: Bool {
        source == nil && needsLogin && readFailed && guardLoginExpiredAt != nil
    }

    package init(id: UUID = UUID(), owner: String, account: String, name: String, poolID: UUID? = nil) {
        self.id = id
        self.owner = owner
        self.account = account
        self.name = name
        self.harness = nil
        self.poolID = poolID
        self.needsLogin = false
        self.readFailed = false
        self.guardLoginExpiredAt = nil
        self.history = UsageHistory()
    }
    package func current(at now: Date) -> Reading? {
        guard source != .cockpit, source != .apiKey, !needsLogin, !readFailed, let r = history.last, account == r.account, r.fresh(at: now) else { return nil }
        return r
    }

    /// Display only. Guarding, API eligibility and manual resets must use current(at:).
    package func displayedReading(at now: Date) -> Reading? {
        guard source != .cockpit, source != .apiKey, !needsLogin, let last = history.last,
            last.account == account, !account.isEmpty, last.checked <= now, last.fresh(at: last.checked)
        else { return nil }
        return last
    }

    package var canRefreshQuota: Bool {
        !needsLogin && (source == nil || source == .linkedCodex)
    }
}

/// One failing connection must not change the polling rate of other accounts.
package struct QuotaRefreshSchedule {
    private var retries: [UUID: (delay: TimeInterval, due: Date)] = [:]

    package init() {}

    package mutating func failed(_ id: UUID, at now: Date) {
        let delay = min(60, (retries[id]?.delay ?? 4) * 2)
        retries[id] = (delay, now + delay)
    }

    package mutating func clear(_ id: UUID) {
        retries[id] = nil
    }

    package func nextCheck(for profile: Profile, at now: Date, waiting: Bool = false, guarded: Bool = false) -> Date? {
        guard profile.canRefreshQuota else { return nil }
        if let retry = retries[profile.id] { return retry.due }
        guard let reading = profile.current(at: now), let remaining = reading.limiting?.remaining else { return now }
        // Refresh before the five-minute validity boundary, even if the window is hidden.
        let interval: TimeInterval
        if guarded && remaining <= 5 { interval = 1 }
        else if waiting || guarded { interval = 8 }
        else { interval = remaining <= 20 ? 30 : remaining <= 50 ? 90 : 240 }
        return min(reading.checked + interval, reading.windows.compactMap(\.reset).min() ?? .distantFuture)
    }
}

/// Display only. Assess eligibility and exhaustion against the full scope.
package struct QuotaAverages {
    private let readings: [Reading]
    package let missing: Int

    fileprivate init(_ members: [Profile], at now: Date) {
        readings = members.compactMap { member in
            guard let reading = member.current(at: now), reading.confirmedRemaining != nil else { return nil }
            return reading
        }
        missing = members.count - readings.count
    }

    /// Each account contributes its tightest limit, or its tightest window
    /// of the requested duration. A missing window only affects that average.
    package func remainingPercent(minutes: Int? = nil) -> Double? {
        let values = readings.compactMap { reading -> Double? in
            guard let minutes else { return reading.confirmedRemaining }
            return reading.windows.lazy.filter { $0.minutes == minutes }.map(\.remaining).min()
        }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    package var nextReset: Date? {
        readings.lazy.flatMap(\.windows).compactMap(\.reset).min()
    }
}

package enum TaskScope: Codable, Sendable, Equatable {
    case single(UUID)
    case pool(UUID)

    package func candidates(_ profiles: [Profile]) -> [Profile] {
        switch self {
        case .single(let id): profiles.filter { $0.id == id && $0.source != .apiKey && $0.source != .cockpit }
        case .pool(let id): profiles.filter { $0.poolID == id && $0.source != .apiKey && $0.source != .cockpit }
        }
    }

    package enum Availability { case available, exhausted, unknown }

    package func quotaAverages(in profiles: [Profile], at now: Date) -> QuotaAverages {
        QuotaAverages(candidates(profiles), at: now)
    }

    package func remainingPercent(in profiles: [Profile], at now: Date) -> Double? {
        quotaAverages(in: profiles, at: now).remainingPercent()
    }

    package func availability(in profiles: [Profile], at now: Date) -> Availability {
        let list = candidates(profiles)
        guard !list.isEmpty else { return .unknown }
        var allEmpty = true
        for profile in list {
            guard let reading = profile.current(at: now) else { allEmpty = false; continue }
            if reading.usable(at: now, for: profile.account) { return .available }
            if reading.limiting?.remaining != 0 { allEmpty = false }
        }
        return allEmpty ? .exhausted : .unknown
    }

    /// Only called for an explicit new window choice. Never rotates a running subscription.
    package func selection(from profiles: [Profile], compatible: Set<UUID>, at now: Date) -> Profile? {
        ranked(from: profiles, compatible: compatible, at: now).first
    }

    /// Same ordering for launch and presentation. Swift's stable sort retains input order for ties.
    package func ranked(from profiles: [Profile], compatible: Set<UUID>, at now: Date) -> [Profile] {
        var seen = Set<String>()
        let eligible = candidates(profiles).filter { profile in
            compatible.contains(profile.id)
                && profile.current(at: now)?.usable(at: now, for: profile.account) == true
                && seen.insert(profile.account).inserted
        }
        return eligible.sorted { a, b in
            guard let lhs = a.history.last, let rhs = b.history.last else { return false }
            let x = lhs.limiting?.remaining ?? 0, y = rhs.limiting?.remaining ?? 0
            if (x > 20) != (y > 20) { return x > 20 }
            if x <= 20 { return x > y }
            return (lhs.windows.compactMap(\.reset).min() ?? .distantFuture)
                < (rhs.windows.compactMap(\.reset).min() ?? .distantFuture)
        }
    }
}

private extension Array {
    func suffix(while condition: (Element) -> Bool) -> ArraySlice<Element> {
        var i = count
        while i > 0 && condition(self[i - 1]) { i -= 1 }
        return self[i...]
    }
}

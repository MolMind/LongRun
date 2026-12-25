import Foundation

package struct Subscription: Codable, Equatable, Sendable {
    package let plan: String?
    package let until: Date?

    package init(plan: String?, until: Date?) {
        self.plan = plan
        self.until = until
    }

    package static func title(_ raw: String?) -> String? {
        guard var key = raw?.lowercased().filter(\.isLetter) else { return nil }
        if key.hasPrefix("chatgpt") { key.removeFirst(7) }
        if key.hasSuffix("plan") { key.removeLast(4) }
        return switch key {
        case "plus": "Plus"
        case "pro": "Pro"
        case "prolite": "Pro Lite"
        case "promax": "Pro Max"
        case "free": "Free"
        case "go": "Go"
        case "team": "Team"
        case "business", "selfservebusinessprolite", "selfservebusinessusagebased": "Business"
        case "enterprise", "enterprisecbpautomation", "enterprisecbpusagebased", "ent": "Enterprise"
        case "edu": "Edu"
        case "eduplus": "Edu Plus"
        case "edupro": "Edu Pro"
        default: nil
        }
    }

    package func remaining(at now: Date) -> String? {
        guard let until, plan != "Free" else { return nil }
        let seconds = until.timeIntervalSince(now)
        if seconds <= 0 { return "已到期" }
        if seconds < 60 { return "剩余不足 1 分钟" }
        if seconds < 3600 { return "剩余 \(Int(seconds / 60)) 分钟" }
        if seconds < 86400 { return "剩余 \(Int(seconds / 3600)) 小时" }
        return "剩余 \(Int(seconds / 86400)) 天"
    }
}

extension Profile {
    package var subscription: Subscription {
        let liveReading = history.last.flatMap { $0.account == account ? $0 : nil }
        let live = liveReading?.plan
        let stored = cockpitSubscription
        let matches = live == nil || stored?.plan == nil || live == stored?.plan
        return Subscription(plan: live ?? stored?.plan,
                            until: matches ? (liveReading?.subscriptionUntil ?? stored?.until) : nil)
    }
}

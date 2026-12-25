import SwiftUI
import LongRunCore

struct SubscriptionLabel: View {
    let info: Subscription
    let now: Date
    let snapshot: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sweep = false

    var body: some View {
        if info.plan != nil || info.until != nil {
            HStack(spacing: 6) {
                if let plan = info.plan { badge(plan) }
                if let time = info.remaining(at: now) {
                    Text(time).font(.label(11))
                        .foregroundStyle((info.until ?? .distantFuture) <= now + 86400 ? Color.waiting : Color.muted)
                }
            }.fixedSize().padding(.trailing, 4)
                .longTip(info.until.map { "Cockpit 订阅有效期至 " + $0.formatted(date: .long, time: .shortened) }
                    ?? ((info.plan ?? "") + " · 未提供订阅到期时间"))
        }
    }

    private func badge(_ plan: String) -> some View {
        let pro = plan.hasPrefix("Pro")
        let shine = pro || plan == "Plus"
        let colors: [Color] = pro ? [Color(red: 0.30, green: 0.38, blue: 0.86), Color(red: 0.67, green: 0.35, blue: 0.92)] :
            plan == "Plus" ? [Color(red: 0.21, green: 0.29, blue: 0.76), Color(red: 0.49, green: 0.26, blue: 0.79)] :
            [Color.track, Color.track]
        return HStack(spacing: 3) {
            if shine { Image(systemName: "sparkle").font(.system(size: 9, weight: .bold)) }
            Text(plan).font(.system(size: 11, weight: .bold, design: .rounded))
        }.foregroundStyle(shine ? Color.white : Color.ink)
            .padding(.horizontal, 8).frame(height: 19)
            .background {
                LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
                    .overlay {
                        if shine && !reduceMotion && !snapshot {
                            GeometryReader { geo in
                                LinearGradient(colors: [.clear, .white.opacity(0.42), .clear],
                                               startPoint: .leading, endPoint: .trailing)
                                    .frame(width: 18, height: 40).rotationEffect(.degrees(24))
                                    .offset(x: sweep ? geo.size.width + 18 : -34, y: -10)
                                    .animation(.easeInOut(duration: 1.35).delay(3).repeatForever(autoreverses: false),
                                               value: sweep)
                                    .onAppear { sweep = true }
                            }
                        }
                    }.clipShape(Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.24)))
            }
    }
}

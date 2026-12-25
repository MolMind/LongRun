import AppKit
import SwiftUI
import LongRunCore

struct AccountPage: View {
    @ObservedObject var model: PanelModel
    private var filtered: Bool { !model.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            BoardHeader {
                ModeSwitch {
                    filter("全部账号", unassigned: false)
                    filter("未分配", unassigned: true)
                }
                syncButton.padding(.leading, 6)
                Spacer()
                SearchBox(model: model, placeholder: "搜索账号或资源池").frame(maxWidth: 420)
                Pill("添加账号", "user-plus", .primary) { model.addAccount() }
                    .padding(.leading, 5).accessibilityIdentifier("accounts.add")
            }
            GeometryReader { _ in
                let list = model.visibleAccounts
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if list.isEmpty {
                            EmptyBlock(
                                icon: "user", title: filtered ? "没有匹配的账号" : model.unassignedOnly ? "暂无未分配账号" : "暂无账号")
                        } else {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 380), spacing: 12)], spacing: 12) {
                                ForEach(list) { account in
                                    AccountRow(model: model, profile: account)
                                        .accountTarget(.account(account.id))
                                }
                            }
                        }
                    }.padding(.horizontal, 2).padding(.vertical, 3).padding(.bottom, 48)
                }.scrollBounceBehavior(.basedOnSize)
            }
        }
    }

    private var syncButton: some View {
        let refreshing = model.syncingAccounts || !model.refreshingQuotaIDs.isEmpty
        let enabled = model.online && !model.syncingAccounts && !model.quotaRefreshCandidates.isEmpty
        return Button(action: model.refreshAccounts) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(refreshing ? Color.live : Color.muted)
                .frame(width: 32, height: 32)
                .modifier(Surface(fill: .surface, radius: 16))
                .overlay {
                    if refreshing {
                        QuotaRefreshBeam(snapshot: model.snapshot).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(!enabled && !refreshing ? 0.45 : 1)
        .accessibilityLabel("同步账号状态")
        .accessibilityValue(refreshing ? "正在同步" : "")
        .accessibilityIdentifier("accounts.sync")
        .longTip("同步账号状态")
    }

    private func filter(_ text: String, unassigned: Bool) -> some View {
        ModeButton(title: text, selected: model.unassignedOnly == unassigned) {
            model.unassignedOnly = unassigned
        }
    }
}

struct Grip: View {
    var body: some View {
        Canvas { context, _ in
            for x in [1, 6] {
                for y in [1, 6, 11] {
                    context.fill(
                        Path(ellipseIn: CGRect(x: x, y: y, width: 2, height: 2)), with: .color(.caption.opacity(0.72)))
                }
            }
        }.frame(width: 10, height: 14).accessibilityHidden(true)
    }
}

struct Avatar: View {
    let profile: Profile
    var size: CGFloat = 31
    var refreshing = false
    var snapshot = false

    var body: some View {
        HarnessIcon(harness: profile.harness, size: size)
            .overlay {
                if refreshing {
                    QuotaRefreshBeam(snapshot: snapshot)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

private struct QuotaRefreshBeam: View {
    let snapshot: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let still = snapshot || reduceMotion
        let sweep = AngularGradient(stops: [
            .init(color: .clear, location: 0.62),
            .init(color: .live.opacity(0.18), location: 0.72),
            .init(color: .live, location: 0.94),
            .init(color: .white, location: 0.975),
            .init(color: .clear, location: 1)
        ], center: .center)
        Circle().strokeBorder(Color.live.opacity(0.26), lineWidth: 1)
            .overlay {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: still)) { frame in
                    let phase = still ? 0.85 : frame.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: 1.45) / 1.45
                    Circle().strokeBorder(sweep, lineWidth: 2.25)
                        .shadow(color: .live.opacity(0.8), radius: 3)
                        .rotationEffect(.degrees(phase * 360))
                }
            }
            .padding(-2)
    }
}

struct HarnessIcon: View {
    let harness: String?
    var size: CGFloat = 31

    private var harnessName: String {
        let value = harness?.lowercased() ?? "codex"
        return value.contains("claude") ? "claude" : "codex"
    }

    var body: some View {
        Group {
            if let url = Bundle.module.url(forResource: harnessName, withExtension: "png"),
               let icon = NSImage(contentsOf: url) {
                Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit).padding(size * 0.10)
            } else {
                Image(systemName: "terminal").font(.system(size: size * 0.46, weight: .semibold))
            }
        }
        .foregroundStyle(Color.ink)
        .frame(width: size, height: size)
        .background(Color.subtle, in: Circle())
        .accessibilityLabel(harnessName.capitalized)
    }
}

private struct AccountRow: View {
    @ObservedObject var model: PanelModel
    let profile: Profile
    @State private var hovered = false
    private var pool: ResourcePool? { model.book.pool(profile.poolID) }
    private var current: Reading? { profile.current(at: model.now) }
    private var opening: Bool { model.launchingAccountIDs.contains(profile.id) }
    private var opened: Bool { model.openAccountIDs.contains(profile.id) || model.foregroundAccount == profile.id }
    @Environment(\.longRunContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 19, style: .continuous)
        let quotas = model.accountQuota(profile)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Grip().frame(width: 20, height: 40).movableAccount(profile, in: model) { }
                Avatar(profile: profile, size: 40, refreshing: model.refreshingQuotaIDs.contains(profile.id),
                    snapshot: model.snapshot)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        model.searchText(profile.displayName).font(.heading(16)).lineLimit(1)
                            .truncationMode(.middle).longTip(profile.displayName)
                        if opening {
                            MutedLabel("启动中", .ink)
                        } else if opened {
                            MutedLabel(model.foregroundAccount == profile.id ? "使用中" : "已打开", .ink)
                        }
                    }
                    HStack(spacing: 5) {
                        SubscriptionLabel(info: profile.subscription, now: model.now, snapshot: model.snapshot)
                        if profile.source == .linkedCodex {
                            MutedLabel("本机只读", .muted)
                        }
                        MutedLabel(pool?.name ?? "未分配", pool == nil ? .caption : .muted)
                            .lineLimit(1).longTip(pool?.name ?? "未分配")
                    }.font(.label(12)).foregroundStyle(Color.muted)
                }
                Spacer(minLength: 0)
                HStack(spacing: 7) {
                    if profile.source != .apiKey { accountControls }
                    OperationButton(model: model, target: .account(profile.id), name: profile.displayName)
                }.fixedSize()
            }
            if !quotas.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    AccountQuotaMeters(windows: quotas, animate: !model.snapshot)
                    if current?.allowed != true {
                        Text(model.accountStatus(profile)).font(.label(12)).foregroundStyle(Color.muted)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(model.accountStatus(profile)).font(.label(13))
                    .foregroundStyle(profile.needsLogin ? Color.danger : Color.muted)
            }
            if let sample = profile.cockpitSnapshot, profile.source == .cockpit {
                Text("Cockpit 快照 · " + sample.at.formatted(date: .numeric, time: .shortened)
                     + " · 5 小时 " + (sample.short.map { "\($0)%" } ?? "—")
                     + " · 周额度 " + (sample.weekly.map { "\($0)%" } ?? "—"))
                    .font(.label(11)).foregroundStyle(Color.muted)
            }
        }
        .padding(14).frame(maxWidth: .infinity, minHeight: 136, alignment: .topLeading)
        .overlay {
            if model.motion.target == .account(profile.id) {
                DragInteractionBeam(cornerRadius: 23)
            }
        }
        .background(hovered ? Color.track.opacity(0.55) : Color.sidebar, in: shape)
        .overlay(shape.strokeBorder(contrast ? Color.ink.opacity(0.5) : .clear).allowsHitTesting(false))
        .overlay {
            if opening || opened {
                AccountBeam(snapshot: model.snapshot).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .contentShape(shape)
        .onHover { hovered = $0 }
        .accessibilityIdentifier("account.row." + profile.id.uuidString)
    }

    @ViewBuilder private var accountControls: some View {
        let launchBlock = model.independentLaunchBlock(profile)
        let launch = launchBlock ?? (profile.source == .cockpit ? "网页授权并打开 Codex"
            : opened ? "切回此账号的 Codex 窗口" : "打开此账号的 Codex 窗口")
        let active = opened && launchBlock == nil
        let count = current?.resetCredits
        let status = count.map { "剩余 \($0) 次" } ?? "未获取到重置次数"
        let linked = profile.source == .linkedCodex
        let blocked = profile.needsLogin || linked || (count ?? 0) <= 0
        let hint = linked ? "本机关联为只读，请在 Codex 中重置" : profile.needsLogin ? "请先登录此账号" : "手动重置额度"
        Button { model.launchAccount(profile.id) } label: {
            Image(systemName: "play.fill").font(.system(size: 12, weight: .semibold))
                .foregroundStyle(active ? Color.inverse : Color.ink)
                .frame(width: 28, height: 28).background(active ? Color.ink : Color.surface, in: Circle())
                .contentShape(Circle())
        }.buttonStyle(.plain).disabled(launchBlock != nil).opacity(launchBlock == nil ? 1 : 0.42)
            .accessibilityLabel(launch)
            .accessibilityIdentifier("account.launch." + profile.id.uuidString)
            .longTip(launch)
        Button { model.push(.resetQuota(profile.id)) } label: {
            Image(systemName: "arrow.counterclockwise").font(.system(size: 14, weight: .semibold))
                .foregroundStyle(blocked ? Color.caption : Color.ink)
                .frame(width: 28, height: 28).background(Color.surface, in: Circle()).contentShape(Circle())
        }.buttonStyle(.plain).disabled(blocked).opacity(blocked ? 0.46 : 1)
            .accessibilityLabel("手动重置额度，" + status)
            .accessibilityIdentifier("account.reset." + profile.id.uuidString)
            .overlay(alignment: .bottom) {
                if let count, count > 0 {
                    Text("\(count) 次").font(.figure(10)).foregroundStyle(Color.caption)
                        .fixedSize().offset(y: 16).allowsHitTesting(false)
                }
            }
            .longTip(hint + " · " + status)
    }
}

private struct AccountBeam: View {
    let snapshot: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let still = snapshot || reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: still)) { frame in
            let phase = still ? 0.32 : (frame.date.timeIntervalSinceReferenceDate / 5).truncatingRemainder(dividingBy: 1)
            Canvas { context, size in
                let path = RoundedRectangle(cornerRadius: 19, style: .continuous)
                    .inset(by: 1).path(in: CGRect(origin: .zero, size: size))
                context.stroke(path, with: .color(Color.ink.opacity(0.17)), lineWidth: 1)
                for i in 0..<36 {
                    let t = Double(i + 1) / 36
                    let start = (phase + Double(i) * 0.005).truncatingRemainder(dividingBy: 1)
                    let end = start + 0.0052
                    var segment = path.trimmedPath(from: start, to: min(1, end))
                    if end > 1 { segment.addPath(path.trimmedPath(from: 0, to: end - 1)) }
                    let tint = Color(white: i < 28 ? 0.53 + t * 0.13 : 0.7 + (t - 0.78) * 1.35)
                    context.stroke(segment, with: .color(Color.gray.opacity(t * 0.22)), lineWidth: 6)
                    context.stroke(segment, with: .color(tint.opacity(t)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                }
            }
        }
    }
}

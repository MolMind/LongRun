import SwiftUI
import LongRunCore

/// Natural height until the list reaches its budget. Header and primary actions stay fixed.
struct FittingList<Content: View>: View {
    let cap: CGFloat
    @ViewBuilder let content: () -> Content
    var body: some View {
        ViewThatFits(in: .vertical) {
            content().fixedSize(horizontal: false, vertical: true)
            ScrollView { content().frame(maxWidth: .infinity).scrollTargetLayout() }
                .frame(height: max(48, cap))
                .scrollBounceBehavior(.basedOnSize)
        }.frame(minHeight: 30, maxHeight: max(48, cap)).fixedSize(horizontal: false, vertical: true)
    }
}

private struct OpacityAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

/// Shared by the menu popover and the non-activating desktop panel.
struct Panel: View {
    static let width: CGFloat = 304
    static let maxHeight: CGFloat = 380

    @ObservedObject var model: PanelModel
    var pinned = false
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var showingOpacity = false
    var resize: (CGSize) -> Void = { _ in }

    private var surfaceOpacity: Double { pinned ? model.panelOpacity : 1 }

    var body: some View {
        let guarded = model.guardedPools
        let other = model.book.pools.filter { !model.guardedPool($0.id) }
        VStack(spacing: 0) {
            header
            FittingList(cap: min(model.screenHeight, Self.maxHeight) - 58) {
                if model.summaryMode == .pools {
                    VStack(alignment: .leading, spacing: 6) {
                        if guarded.isEmpty && other.isEmpty {
                        VStack(spacing: 5) {
                            BrandMark(size: 27)
                            Text("暂无守护任务或资源池").font(.label(12)).foregroundStyle(Color.muted)
                        }
                        .frame(maxWidth: .infinity).frame(height: 70)
                        .background(Color.sidebar.opacity(surfaceOpacity), in: RoundedRectangle(cornerRadius: 12))
                    }
                        ForEach(guarded) { pool in guardRow(pool) }
                        ForEach(other) { pool in poolRow(pool) }
                    }.padding(.horizontal, 1).padding(.bottom, 3)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(model.book.accounts.filter { $0.source != .apiKey && $0.source != .cockpit }) { account in
                            accountRow(account)
                        }
                    }.padding(.horizontal, 1).padding(.bottom, 3)
                }
            }
        }
        .padding(.horizontal, 10).padding(.bottom, 10)
        .frame(width: Self.width)
        .frame(minHeight: pinned ? 100 : nil)
        .scrollIndicators(.hidden)
        .font(.label(12)).foregroundStyle(Color.ink)
        .environment(\.longRunContrast, contrast == .increased)
        .highPriorityGesture(DragGesture(minimumDistance: 12).onEnded { value in
            guard abs(value.translation.width) > abs(value.translation.height) * 1.25,
                  abs(value.translation.width) > 24 else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                model.summaryMode = value.translation.width < 0 ? .accounts : .pools
            }
        })
        .background(Color.paper.opacity(surfaceOpacity)).fixedSize()
        .tipLayer(disabled: showingOpacity)
        .overlayPreferenceValue(OpacityAnchor.self) { anchor in
            if pinned, showingOpacity, let anchor {
                GeometryReader { proxy in
                    TipPlacement(target: proxy[anchor]) { opacityTip }
                }
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { resize($0) }
    }

    private var header: some View {
        let action: OperationTip = pinned ? .returnToMenu : .pin
        return HStack(spacing: 7) {
            HStack(spacing: 6) {
                Brand(size: 15)
                if model.demo { MutedLabel("演示", .brand) }
                Spacer(minLength: 0)
                if model.attention > 0 {
                    Text("\(model.attention) 待处理").foregroundStyle(Color.danger).lineLimit(1)
                }
            }
            .frame(height: 40)
            .overlay { if pinned { PanelDragHandle() } }
            if pinned {
                Button { showingOpacity.toggle() } label: {
                    Image(systemName: "circle.lefthalf.filled").font(.system(size: 13, weight: .semibold))
                        .frame(width: 25, height: 25)
                        .background(showingOpacity ? Color.ink : Color.subtle, in: Circle())
                        .foregroundStyle(showingOpacity ? Color.inverse : Color.ink)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain).longTip("调整浮窗透明度").accessibilityLabel("调整浮窗透明度")
                .accessibilityIdentifier("summary.opacity")
                .anchorPreference(key: OpacityAnchor.self, value: .bounds) { $0 }
            }
            Button { model.summaryMode = model.summaryMode == .pools ? .accounts : .pools } label: {
                Image(systemName: model.summaryMode == .pools ? "person.2" : "square.stack.3d.up")
                    .font(.system(size: 12, weight: .semibold)).frame(width: 25, height: 25)
                    .background(model.summaryMode == .accounts ? Color.ink : Color.subtle, in: Circle())
                    .foregroundStyle(model.summaryMode == .accounts ? Color.inverse : Color.ink)
            }.buttonStyle(.plain)
                .longTip(model.summaryMode == .pools ? "查看账号额度" : "查看资源池")
                .accessibilityLabel(model.summaryMode == .pools ? "查看账号额度" : "查看资源池")
                .accessibilityIdentifier("summary.mode")
            Button { model.openClient?() } label: {
                Icon("app-window", 15).frame(width: 25, height: 25)
                    .background(Color.subtle, in: Circle()).contentShape(Circle())
            }.buttonStyle(.plain).longTip("打开客户端").accessibilityLabel("打开客户端")
                .accessibilityIdentifier("summary.open")
            Button {
                if pinned { model.unpinMenu?() } else { model.pinMenu?() }
            } label: {
                Icon(action.symbol, 16, weight: 2)
                    .frame(width: 25, height: 25).foregroundStyle(pinned ? Color.inverse : Color.ink)
                    .background(pinned ? Color.ink : Color.subtle, in: Circle()).contentShape(Circle())
            }.buttonStyle(.plain).operationTip(action).accessibilityLabel(action.title)
                .accessibilityIdentifier(pinned ? "summary.return" : "summary.pin")
        }.padding(.horizontal, 3).frame(height: 44)
    }

    private var opacityTip: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("浮窗透明度").font(.label(12))
            HStack(spacing: 7) {
                Slider(value: $model.panelOpacity, in: 0...1)
                    .controlSize(.small).tint(Color.inverse).accessibilityLabel("浮窗透明度")
                Text("\(Int((model.panelOpacity * 100).rounded()))%")
                    .font(.figure(11, .semibold)).frame(width: 33, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8).frame(width: 168)
        .foregroundStyle(Color.inverse)
        .background(Color.ink, in: RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.2), radius: 6, y: 3)
        .accessibilityIdentifier("summary.opacity.tip")
    }

    private func guardRow(_ pool: ResourcePool) -> some View {
        let quota = model.poolQuota(pool)
        let status = model.codexStatus(pool)
        return VStack(alignment: .leading, spacing: 5) {
            SessionStatusDots(model: model, sessions: model.conversations(in: pool.id))
            HStack(spacing: 6) {
                Text(pool.name).font(.heading(13)).lineLimit(1).longTip(pool.name)
                Spacer(minLength: 1)
                GuardElapsedTime(model: model, granted: model.journal.state.guards[pool.id]?.granted, size: 12, status: status)
                    .fixedSize()
            }
            QuotaMeter(summary: quota, height: 4, animate: !model.snapshot, showsValue: false)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color.sidebar.opacity(surfaceOpacity), in: RoundedRectangle(cornerRadius: 12))
    }

    private func poolRow(_ pool: ResourcePool) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 6) {
                Icon("stack-2", 13)
                Text(pool.name).font(.heading(13)).lineLimit(1).longTip(pool.name)
                if model.activeAPIs.contains(pool.id) { MutedLabel("API") }
                Spacer(minLength: 2)
                Text(model.status(pool)).foregroundStyle(Color.muted).fixedSize()
            }
            if !model.book.members(pool.id).isEmpty {
                QuotaMeter(summary: model.poolQuota(pool), height: 6, animate: !model.snapshot)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Color.sidebar.opacity(surfaceOpacity), in: RoundedRectangle(cornerRadius: 12))
    }

    private func accountRow(_ profile: Profile) -> some View {
        let windows = model.accountQuota(profile)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(profile.displayName).font(.heading(12)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 2)
                Text(model.accountStatus(profile)).font(.figure(10)).foregroundStyle(Color.muted).lineLimit(1)
            }
            ForEach(windows) { quota in
                HStack(spacing: 6) {
                    Text(quota.title).font(.figure(10)).foregroundStyle(Color.muted).frame(width: 35, alignment: .leading)
                    QuotaMeter(summary: quota.summary, height: 6, animate: !model.snapshot, showsValue: true)
                    Text(quota.reset).font(.figure(9)).foregroundStyle(Color.muted).fixedSize()
                }
            }
        }.padding(.horizontal, 10).padding(.vertical, 7)
            .background(Color.sidebar.opacity(surfaceOpacity), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct SessionStatusDots: View {
    let model: PanelModel
    let sessions: [Conversation]

    var body: some View {
        let now = model.demo ? model.now : Date()
        let deadlines = sessions.compactMap { model.journal.state.records[$0.id]?.sessionDotUntil }
        // Refresh at the exact deadlines even when account polling is paused.
        TimelineView(.explicit([now] + deadlines.filter { $0 > now }.sorted())) { context in
            HStack(spacing: 5) {
                ForEach(visible(at: context.date)) { session in
                    Circle().fill(session.status.sessionColor).frame(width: 7, height: 7)
                        .accessibilityLabel(session.title + " · " + session.status.label)
                }
                Spacer(minLength: 0)
            }
            .frame(height: 10)
            .accessibilityElement(children: .combine)
        }
    }

    func visible(at date: Date) -> [Conversation] {
        sessions.compactMap { session -> Conversation? in
            guard let deadline = model.journal.state.records[session.id]?.sessionDotUntil else { return session }
            guard date < deadline else { return nil }
            var dot = session
            if dot.status == .disconnected { dot.status = .ended }
            return dot
        }.sorted { $0.recent < $1.recent }
    }
}

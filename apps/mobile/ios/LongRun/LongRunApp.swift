import SwiftUI

@main struct LongRunApp: App {
    @Environment(\.scenePhase) private var phase
    @State private var model: MobileStore

    init() {
        #if DEBUG && targetEnvironment(simulator)
            if CommandLine.arguments.contains("--demo") {
                _model = State(initialValue: MobileStore(samples: Demo.fixtures(managed: true)))
                return
            }
        #endif
        _model = State(initialValue: MobileStore())
    }

    var body: some Scene {
        WindowGroup {
            MainView()
            .id(ObjectIdentifier(model))
            .scrollIndicators(.hidden)
            .environment(model)
            .environment(\.locale, Locale(identifier: "zh_Hans_CN"))
            .tint(Color.brand)
            .foregroundStyle(Color.ink)
            .overlay { BackgroundCover() }
            .onAppear { if phase == .active { model.resume() } }
            .onChange(of: phase) { _, value in
                if value == .active { model.resume() }
                if value == .background { model.suspend() }
            }
        }
    }
}

enum SectionTab: String, CaseIterable, Identifiable {
    case inbox, accounts, pools, devices
    var id: String { rawValue }
    var title: String {
        switch self {
        case .inbox: "待处理"
        case .accounts: "账号"
        case .pools: "资源池"
        case .devices: "设备"
        }
    }
    var symbol: String {
        switch self {
        case .inbox: "sparkle"
        case .accounts: "person.crop.circle"
        case .pools: "square.stack.3d.up"
        case .devices: "laptopcomputer"
        }
    }
}

enum Route: Hashable {
    case device(String)
    case session(SessionKey)

    var deviceId: String {
        switch self {
        case .device(let id): id
        case .session(let key): key.deviceId
        }
    }
}

@MainActor @Observable
final class Navigation {
    var tab: SectionTab = .inbox
    var path: [Route] = []
    var pairing = false
    var infoId: String?
    var showPicker = false

    func select(_ tab: SectionTab) {
        path.removeAll()
        self.tab = tab
    }

    func openDevice(_ id: String, store: MobileStore) {
        store.selectedId = id
        tab = .devices
        path = [.device(id)]
    }

    func openSession(_ key: SessionKey, store: MobileStore) {
        store.selectedId = key.deviceId
        if path.isEmpty { path = [.device(key.deviceId), .session(key)] } else { path.append(.session(key)) }
    }
}

struct MainView: View {
    @Environment(MobileStore.self) private var store
    @State private var nav = Navigation()
    @FocusState private var composing: String?

    var body: some View {
        @Bindable var store = store
        ZStack {
            PaperBackground()
            if store.storageFailed {
                VStack(spacing: 16) {
                    EmptyNote(icon: "lock", title: ClientError.storage.localizedDescription)
                    Button("重试") {
                        store.load(); store.resume()
                    }.buttonStyle(ActionButton())
                }.padding(24)
            } else if store.devices.isEmpty {
                Welcome()
            } else {
                TimelineView(.periodic(from: .now, by: 5)) { clock in
                    content(now: clock.date)
                }
            }
        }
        .fullScreenCover(isPresented: $nav.pairing) {
            PairingSheet().overlay { BackgroundCover() }
        }
        .sheet(isPresented: Binding(get: { nav.infoId != nil }, set: { if !$0 { nav.infoId = nil } })) {
            if let id = nav.infoId { DeviceInfo(id: id).overlay { BackgroundCover() } }
        }
        .environment(nav)
        .onChange(of: nav.path) { _, path in
            // After leaving an inbox detail, the Codex list belongs to Devices.
            if case .device = path.last, nav.tab == .inbox { nav.tab = .devices }
        }
        .alert("LongRun", isPresented: Binding(get: { store.alert != nil }, set: { if !$0 { store.alert = nil } })) {
            Button("好") { store.alert = nil }
        } message: {
            Text(store.alert ?? "")
        }
        .onChange(of: store.devices.map(\.id)) { old, new in
            nav.showPicker = false
            if let id = nav.infoId, !new.contains(id) { nav.infoId = nil }
            if new.isEmpty || nav.path.contains(where: { !new.contains($0.deviceId) }) { nav.select(.devices) }
            if new.count > old.count { nav.select(.devices) }
        }
    }

    private func content(now: Date) -> some View {
        let pending = store.pending(at: now)
        return VStack(spacing: 0) {
            NavigationStack(path: $nav.path) {
                Group {
                    switch nav.tab {
                    case .inbox: Inbox(keys: pending, now: now)
                    case .accounts: Accounts(now: now)
                    case .pools: Pools(now: now)
                    case .devices: Devices(now: now)
                    }
                }
                .id(nav.tab)
                .navigationDestination(for: Route.self) { route in
                    switch route {
                    case .device(let id): DeviceSessions(deviceId: id, now: now)
                    case .session(let key): Detail(key: key, now: now, composing: $composing)
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if composing == nil {
                    BottomBar(count: pending.count).padding(.horizontal, 10).padding(.bottom, 6)
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if nav.showPicker { DevicePicker(now: now) }
        }
    }
}

struct Header: View {
    @Environment(MobileStore.self) private var store
    @Environment(Navigation.self) private var nav
    let now: Date

    var body: some View {
        let all = nav.path.isEmpty && (nav.tab == .inbox || nav.tab == .devices)
        HStack(spacing: 8) {
            Brand()
            Spacer(minLength: 0)
            Button {
                nav.showPicker.toggle()
            } label: {
                HStack(spacing: 6) {
                    if !all, let device = store.selected {
                        StatusDot(color: device.ready(at: now) ? .positive : .quiet)
                    }
                    Text(all ? "全部设备" : store.selected?.name ?? "切换设备")
                        .font(.caption.weight(.semibold)).cardText(lines: 1).minimumScaleFactor(0.84)
                        .multilineTextAlignment(.leading)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(
                        Color.muted)
                }
                .padding(.horizontal, 11).frame(minHeight: 30).background(Color.tile.opacity(0.76), in: Capsule())
                .overlay { Capsule().strokeBorder(Color.line) }
                .shadow(color: .black.opacity(0.04), radius: 6, y: 2)
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(Press()).accessibilityLabel("切换设备")
            .accessibilityValue(all ? "全部设备" : store.selected?.name ?? "")
            .accessibilityIdentifier("switchDevice")
        }
        .padding(.horizontal, 18).padding(.top, 6).padding(.bottom, 5)
    }
}

private struct DevicePicker: View {
    @Environment(MobileStore.self) private var store
    @Environment(Navigation.self) private var nav
    let now: Date

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.07).ignoresSafeArea().onTapGesture { nav.showPicker = false }
            VStack(alignment: .leading, spacing: 5) {
                Text("切换设备").font(.caption.weight(.semibold)).foregroundStyle(Color.muted)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                ViewThatFits(in: .vertical) {
                    choices.fixedSize(horizontal: false, vertical: true)
                    ScrollView { choices }.scrollIndicators(.hidden)
                }
            }
            .padding(8).frame(maxWidth: 304).glassCard()
            .padding(.top, 52).padding(.horizontal, 12).padding(.bottom, 12)
            .accessibilityAddTraits(.isModal)
        }
        .accessibilityAction(.escape) { nav.showPicker = false }
    }

    private var choices: some View {
        VStack(spacing: 3) {
            ForEach(store.devices) { device in
                Button {
                    nav.showPicker = false
                    store.selectedId = device.id
                    if !nav.path.isEmpty || nav.tab == .devices || nav.tab == .inbox {
                        nav.openDevice(device.id, store: store)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image("Codex").renderingMode(.template).resizable().frame(width: 23, height: 23)
                            .foregroundStyle(Color.ink).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(device.name).font(.footnote.weight(.semibold)).cardText()
                            Text(device.pickerSummary)
                                .font(.caption2).foregroundStyle(Color.muted)
                        }
                        Spacer(minLength: 0)
                        StatusDot(color: device.ready(at: now) ? .positive : .quiet)
                    }
                    .padding(10)
                    .background(
                        store.selectedId == device.id ? Color.wash : .clear, in: RoundedRectangle(cornerRadius: 13)
                    )
                    .contentShape(Rectangle())
                }.buttonStyle(Press()).accessibilityIdentifier("select." + device.id)
            }
        }
    }
}

private struct BottomBar: View {
    @Environment(Navigation.self) private var nav
    let count: Int
    var body: some View {
        HStack(spacing: 0) {
            ForEach(SectionTab.allCases) { tab in
                let selected = nav.tab == tab
                let badge = tab == .inbox && count > 0 && !selected
                Button {
                    nav.select(tab)
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.symbol).font(.system(size: 18, weight: .medium)).frame(height: 21)
                            .overlay(alignment: .topTrailing) {
                                if badge {
                                    Text(count > 99 ? "99+" : "\(count)").font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.white).padding(.horizontal, 4).frame(
                                            minWidth: 16, minHeight: 16
                                        )
                                        .background(Color(rgb: 0x006BC7), in: Capsule()).offset(x: 14, y: -5)
                                }
                            }
                        Text(tab.title).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75)
                    }
                    .foregroundStyle(selected ? Color.ink : Color.muted)
                    .frame(maxWidth: .infinity, minHeight: 50).padding(.vertical, 1)
                    .background(selected ? Color.wash : .clear, in: RoundedRectangle(cornerRadius: 16))
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(tab.title)
                .accessibilityValue(tab == .inbox ? "\(count) 项待处理" : "")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("tab." + tab.id)
                .buttonStyle(Press())
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(6).frame(maxWidth: 540)
        .background {
            RoundedRectangle(cornerRadius: 23).fill(Color.tile.opacity(0.9))
                .shadow(color: Color(rgb: 0x282244).opacity(0.12), radius: 13, y: 6)
        }
        .overlay { RoundedRectangle(cornerRadius: 23).strokeBorder(Color.line) }
    }
}

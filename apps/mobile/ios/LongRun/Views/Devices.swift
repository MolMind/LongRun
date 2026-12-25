import SwiftUI

extension DeviceState {
    var sessionSummary: String {
        guard let snapshot else { return "等待同步" }
        return "\(snapshot.sessionCount) 个守护会话"
    }

    var pickerSummary: String {
        guard let snapshot, binding.scopes.contains(.accounts) else { return sessionSummary }
        return "\(snapshot.accounts.count) 个账号 · " + sessionSummary
    }
}

struct Inbox: View {
    @Environment(MobileStore.self) private var store
    @Environment(Navigation.self) private var nav
    @Environment(\.dynamicTypeSize) private var size
    let keys: [SessionKey]
    let now: Date

    var body: some View {
        LazyVStack(spacing: 11) {
            if keys.isEmpty { EmptyNote(icon: "checkmark", title: "暂无待处理事项") }
            ForEach(keys) { key in
                if let device = store.device(key.deviceId), let session = device.snapshot?.session(key) {
                    Button {
                        nav.openSession(key, store: store)
                    } label: {
                        card(session, device).multilineTextAlignment(.leading).padding(15).glassCard()
                    }
                    .buttonStyle(Press()).accessibilityIdentifier(
                        "task.\(key.deviceId).\(key.codexInstanceId).\(key.sessionId)")
                }
            }
        }.screenScroll()
    }

    @ViewBuilder
    private func card(_ session: GuardSession, _ device: DeviceState) -> some View {
        let title = Text(session.title).font(.subheadline.weight(.semibold)).cardText()
        let ring = QuotaRing(value: session.quota, live: device.ready(at: now))
        let source = VStack(alignment: .leading, spacing: 3) {
            status(session, nil)
            Text(device.name).foregroundStyle(Color.muted).cardText()
        }.font(.caption.weight(.medium))
        if size.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ring
                    title
                    Spacer(minLength: 0)
                    Chevron()
                }
                source
                DeviceStatus(device: device, now: now)
            }
        } else {
            HStack(spacing: 12) {
                ring
                VStack(alignment: .leading, spacing: 6) {
                    title
                    ViewThatFits(in: .horizontal) {
                        status(session, device).font(.caption.weight(.medium)).fixedSize()
                        status(session, device).font(.caption2.weight(.medium)).fixedSize()
                        source
                    }
                    DeviceStatus(device: device, now: now)
                }
                Spacer(minLength: 0)
                Chevron()
            }
        }
    }

    private func status(_ session: GuardSession, _ device: DeviceState?) -> some View {
        HStack(spacing: 5) {
            StatusDot(color: session.state.color, size: 6)
            Text(session.state.title + (device.map { " · " + $0.name } ?? ""))
                .foregroundStyle(session.state.color)
        }
    }
}

struct Devices: View {
    @Environment(MobileStore.self) private var store
    @Environment(Navigation.self) private var nav
    let now: Date

    var body: some View {
        LazyVStack(spacing: 11) {
            ForEach(store.devices) { device in
                Button {
                    nav.openDevice(device.id, store: store)
                } label: {
                    HStack(spacing: 12) {
                        CodexTile()
                        VStack(alignment: .leading, spacing: 5) {
                            Text(device.name).font(.subheadline.weight(.semibold)).cardText()
                            if let model = device.hostInfo?.model {
                                Text(model).font(.caption).foregroundStyle(Color.muted).cardText()
                            }
                            Text(device.sessionSummary).font(.caption).foregroundStyle(Color.muted)
                        }.multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        StatusDot(color: device.ready(at: now) ? .positive : .quiet, size: 8, halo: true)
                            .padding(.trailing, 5)
                    }
                    .padding(15).glassCard()
                }
                .accessibilityValue(device.link.title)
                .accessibilityIdentifier("device." + device.id)
                .buttonStyle(Press())
                .contextMenu {
                    Button("设备与授权", systemImage: "info.circle") { nav.infoId = device.id }
                }
            }
            Button {
                nav.pairing = true
            } label: {
                Label("扫描连接", systemImage: "qrcode.viewfinder")
                    .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 48)
                    .background(Color.wash.opacity(0.75), in: RoundedRectangle(cornerRadius: 16))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16).strokeBorder(
                            Color.quiet.opacity(0.4),
                            style: StrokeStyle(dash: [4]))
                    }
            }.buttonStyle(Press()).accessibilityIdentifier("pair")
        }.screenScroll()
    }
}

// Lazy stacks flatten rows across nested ForEach groups. Session IDs alone are only instance-local.
private struct SessionRow: Identifiable {
    let id: SessionKey
    let session: GuardSession
}

private extension CodexInstance {
    func rows(on device: String) -> [SessionRow] {
        sessions.map {
            SessionRow(id: SessionKey(deviceId: device, codexInstanceId: id, sessionId: $0.id), session: $0)
        }
    }
}

struct DeviceSessions: View {
    @Environment(MobileStore.self) private var store
    @Environment(Navigation.self) private var nav
    let deviceId: String
    let now: Date

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            if let device = store.device(deviceId) {
                HStack {
                    BackLine(name: "设备", suffix: device.name)
                    Button {
                        nav.infoId = device.id
                    } label: {
                        Image(systemName: "info.circle").font(.body).foregroundStyle(Color.muted).frame(
                            width: 44, height: 44)
                    }.accessibilityLabel("设备与授权").accessibilityIdentifier("deviceInfo")
                }
                DeviceStatus(device: device, now: now)
                if let snapshot = device.snapshot {
                    ForEach(snapshot.instances) { instance in
                        HStack(spacing: 11) {
                            CodexTile()
                            Text(instance.displayName).font(.headline).cardText()
                            StatusDot(color: device.ready(at: now) ? .positive : .quiet, size: 7)
                            Spacer(minLength: 0)
                        }
                        .padding(14).glassCard().padding(.top, instance.id == snapshot.instances.first?.id ? 0 : 10)
                        ForEach(instance.rows(on: deviceId)) { row in
                            let session = row.session
                            let key = row.id
                            Button {
                                nav.openSession(key, store: store)
                            } label: {
                                HStack(spacing: 12) {
                                    QuotaRing(value: session.quota, live: device.ready(at: now))
                                    Text(session.title).font(.subheadline.weight(.semibold)).cardText()
                                        .multilineTextAlignment(.leading)
                                    Spacer(minLength: 0)
                                    Chevron()
                                }
                                .padding(.vertical, 12).padding(.horizontal, 14).glassCard()
                            }
                            .buttonStyle(Press()).accessibilityValue(session.state.title)
                            .accessibilityIdentifier("session." + instance.id + "." + session.id)
                        }
                    }
                    if snapshot.sessionCount == 0 { EmptyNote(icon: "rectangle.stack", title: "暂无守护会话") }
                } else {
                    EmptyNote(icon: "arrow.triangle.2.circlepath", title: "等待 Mac 同步")
                }
            }
        }.screenScroll()
    }
}

struct DeviceInfo: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let id: String
    @State private var confirming = false
    @State private var removeLocal = false
    @State private var alias = UserDefaults.standard.string(forKey: PhoneIdentity.aliasKey) ?? ""

    var body: some View {
        NavigationStack {
            if let device = store.device(id) {
                List {
                    Section {
                        LabeledContent("设备", value: device.name)
                        if let info = device.hostInfo {
                            LabeledContent("型号", value: info.model)
                            LabeledContent("系统", value: info.system)
                        }
                        LabeledContent("状态", value: device.link.title)
                        if let date = device.snapshot?.lastSyncedAt {
                            LabeledContent("上次同步") {
                                Text(date, format: .dateTime.month().day().hour().minute().second())
                            }
                        }
                        LabeledContent("公钥指纹") {
                            Text(fingerprint(device.binding.devicePublicKey)).font(.footnote.monospaced())
                        }
                    }
                    if let phone = store.phone, device.binding.sealed == true {
                        Section("此 iPhone") {
                            LabeledContent("名称") {
                                TextField(phone.deviceInfo.name, text: $alias)
                                    .multilineTextAlignment(.trailing).submitLabel(.done)
                                    .onSubmit { store.renamePhone(alias) }
                                    .onChange(of: alias) { _, text in
                                        if text.count > 48 { alias = String(text.prefix(48)) }
                                    }
                            }
                            LabeledContent("型号", value: phone.deviceInfo.model)
                            LabeledContent("设备标识", value: String(phone.id.prefix(8)))
                        }
                    }
                    Section {
                        if !store.isDemo {
                            Button("重新同步") {
                                store.refresh(id); dismiss()
                            }
                        }
                        if device.ready(at: .now) {
                            Button("撤销配对", role: .destructive) { confirming = true }
                                .accessibilityIdentifier("revoke")
                        } else if device.link != .revoking {
                            Button("从此 iPhone 移除", role: .destructive) { removeLocal = true }
                        }
                    }
                }
                .onDisappear { if device.binding.sealed == true { store.renamePhone(alias) } }
                .navigationTitle("设备与授权").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { dismiss() } }
                .confirmationDialog("撤销与 \(device.name) 的配对？", isPresented: $confirming, titleVisibility: .visible) {
                    Button("确认撤销", role: .destructive) {
                        dismiss()
                        Task { await store.revoke(id) }
                    }
                } message: {
                    Text("将清除此设备在 iPhone 上的记录。已交给 Codex 的操作不受影响。")
                }
                .confirmationDialog("仅移除本机记录？", isPresented: $removeLocal, titleVisibility: .visible) {
                    Button("移除记录", role: .destructive) {
                        store.forget(id); dismiss()
                    }
                } message: {
                    Text("当前无法确认远端撤销。请在 Mac 上撤销本机授权。")
                }
            }
        }
        .presentationDetents([.large]).presentationDragIndicator(.visible)
    }
}

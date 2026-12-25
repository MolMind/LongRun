import SwiftUI

struct PairingSheet: View {
    enum Step { case enter, review, waiting, bound }
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var step: Step = .enter
    @State private var showScanner = false
    @State private var busy = false
    @State private var error: String?
    @State private var exchange: PairingExchange?
    @State private var invitation: Invitation?
    @State private var scopes: Set<Scope> = [.sessions]
    @State private var request: Task<Void, Never>?
    @State private var started = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                HStack {
                    Text(step == .bound ? "已连接" : "扫描连接").font(.title2.bold())
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill").font(.title2).symbolRenderingMode(.hierarchical)
                            .foregroundStyle(Color.quiet).frame(width: 44, height: 44)
                    }.accessibilityLabel("关闭")
                }
                if step == .enter {
                    entry
                } else if let invitation {
                    review(invitation)
                }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(Color.danger).accessibilityIdentifier("pair.error")
                }
            }.padding(20)
        }.scrollIndicators(.hidden)
        .background(Color.paper)
        .onDisappear { cancel() }
        .task(id: invitation?.expiresAt) {
            guard let expiry = invitation?.expiresAt else { return }
            do { try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow))) } catch { return }
            if step == .review || step == .waiting { fail(ClientError.expired) }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background && step != .bound {
                cancel()
                showScanner = false
                dismiss()
            }
        }
        .overlay(alignment: .topTrailing) {
            if showScanner {
                ZStack {
                    InviteScanner(
                        scanned: { text in
                            handleScan(text)
                        },
                        unavailable: {
                            showScanner = false
                            error = ClientError.unavailable.localizedDescription
                        }
                    ).ignoresSafeArea()
                    ScanHUD { dismiss() }
                }.ignoresSafeArea()
            }
        }
        .onAppear {
            guard !started, !store.isDemo else { return }
            started = true
            #if DEBUG && targetEnvironment(simulator)
                if CommandLine.arguments.contains("--relay-fixture"),
                    let port = ProcessInfo.processInfo.environment["LONGRUN_FIXTURE_PORT"]
                {
                    lookup(codeValue: "MOBILE", address: "wss://127.0.0.1:" + port)
                    return
                }
            #endif
            beginScan()
        }
    }

    @ViewBuilder private var entry: some View {
        #if DEBUG && targetEnvironment(simulator)
            if store.isDemo {
                VStack(spacing: 12) {
                    Image(systemName: "qrcode.viewfinder").font(.system(size: 54))
                    Text("示例邀请").font(.headline)
                    Text("模拟一台 Mac 发出的一次性邀请。").font(.subheadline).foregroundStyle(Color.muted)
                }.padding(.vertical, 12).frame(maxWidth: .infinity)
                Button("查看示例邀请") {
                    if store.device("extra") != nil { error = ClientError.duplicate.localizedDescription; return }
                    let host = Demo.extra(scopes: Scope.allCases).binding
                    invitation = Invitation(
                        inviteId: "sample", tenantId: host.tenantId, deviceId: host.deviceId,
                        displayName: host.displayName, pairingVersion: 1, devicePublicKey: host.devicePublicKey,
                        agreementPublicKey: host.agreementPublicKey, relay: host.relay,
                        scopes: host.scopes, expiresAt: Date().addingTimeInterval(300))
                    step = .review
                }.buttonStyle(ActionButton()).accessibilityIdentifier("pair.sample")
            }
        #endif
        if !store.isDemo {
            if error != nil {
                Button(action: beginScan) {
                    Label("重新扫描", systemImage: "qrcode.viewfinder")
                }.buttonStyle(ActionButton()).accessibilityIdentifier("pair.scan")
            } else if !showScanner {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(busy ? "正在连接 Mac…" : "正在打开相机…").font(.subheadline).foregroundStyle(Color.muted)
                }.frame(maxWidth: .infinity).padding(.vertical, 14)
            }
        }
    }

    private func beginScan() {
        error = nil
        request = Task {
            let available = await InviteScanner.canScan()
            guard !Task.isCancelled else { return }
            if available {
                showScanner = true
            } else {
                error = ClientError.unavailable.localizedDescription
            }
        }
    }

    private func handleScan(_ text: String) {
        guard showScanner else { return }
        showScanner = false
        guard text.hasPrefix("longrun://pair?") else {
            error = ClientError.invalidInvite.localizedDescription
            return
        }
        lookup(codeValue: text)
    }

    private func review(_ invite: Invitation) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                CodexTile()
                VStack(alignment: .leading, spacing: 5) {
                    Text(invite.displayName).font(.headline)
                    Text(fingerprint(invite.devicePublicKey)).font(.footnote.monospaced()).foregroundStyle(Color.muted)
                }
                Spacer(minLength: 0)
            }.padding(15).glassCard()
            if step == .review {
                Text("请与 Mac 核对公钥指纹并选择权限。").font(.footnote).foregroundStyle(Color.muted)
                ForEach(invite.scopes) { scope in
                    if store.isDemo || exchange?.reference.allowsManagement == true
                        || ![Scope.decisions, .controls, .editPools].contains(scope)
                    {
                        Toggle(scope.title, isOn: toggle(scope))
                            .disabled(
                                scope == .sessions || (scope == .pools && !scopes.contains(.accounts))
                                    || (scope == .editAccounts && !scopes.contains(.accounts))
                                    || (scope == .editPools && !scopes.contains(.pools))
                            )
                            .font(.subheadline).tint(Color.positive).accessibilityIdentifier("scope." + scope.rawValue)
                    }
                }
                HStack {
                    Text("邀请到期")
                    Spacer()
                    Text(invite.expiresAt, style: .timer).monospacedDigit().multilineTextAlignment(.trailing)
                }.font(.footnote).foregroundStyle(Color.muted)
                Button("请求 Mac 批准") { accept() }.buttonStyle(ActionButton()).accessibilityIdentifier("pair.accept")
            } else if step == .waiting {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("等待 Mac 批准").font(.subheadline.weight(.semibold))
                }
                #if DEBUG && targetEnvironment(simulator)
                    if store.isDemo {
                        Button("模拟 Mac 批准") {
                            guard invite.expiresAt > .now else { fail(ClientError.expired); return }
                            let extra = Demo.extra(scopes: Scope.allCases.filter(scopes.contains))
                            store.devices.append(extra)
                            store.selectedId = extra.id
                            step = .bound
                        }.buttonStyle(ActionButton()).accessibilityIdentifier("pair.approveSample")
                    }
                #endif
            } else {
                ForEach(store.device(invite.deviceId)?.binding.scopes ?? []) { scope in
                    Label(scope.title, systemImage: "checkmark").font(.subheadline)
                }
                Button("完成") { dismiss() }.buttonStyle(ActionButton()).accessibilityIdentifier("pair.done")
            }
        }
    }

    private func toggle(_ scope: Scope) -> Binding<Bool> {
        Binding(
            get: { scopes.contains(scope) },
            set: { selected in
                if selected {
                    scopes.insert(scope)
                } else {
                    scopes.remove(scope)
                    if !scopes.contains(.accounts) { scopes.remove(.pools); scopes.remove(.editAccounts) }
                    if !scopes.contains(.pools) { scopes.remove(.editPools) }
                }
            })
    }

    private func lookup(codeValue: String, address: String = "") {
        busy = true
        error = nil
        request = Task {
            do {
                guard let phone = store.phone else { throw ClientError.storage }
                let reference = try InviteReference(code: codeValue, address: address)
                let exchange = try PairingExchange(reference: reference, phone: phone)
                self.exchange = exchange
                let result = try await exchange.lookup()
                try Task.checkCancellation()
                if let previous = store.device(result.deviceId)?.binding {
                    guard result.scanRequired == true, result.devicePublicKey == previous.devicePublicKey,
                        result.agreementPublicKey == previous.agreementPublicKey,
                        result.relay == previous.relay else { throw ClientError.duplicate }
                }
                guard store.devices.isEmpty || store.devices.first?.binding.tenantId == result.tenantId
                else { throw ClientError.rejected }
                if result.scanRequired == true {
                    let binding = try await exchange.accept(Set(result.scopes))
                    try Task.checkCancellation()
                    try store.add(binding)
                    exchange.cancel()
                    dismiss()
                    return
                }
                #if DEBUG && targetEnvironment(simulator)
                    if InviteReference.testHost(result.relay) {
                        invitation = result
                        step = .review
                        busy = false
                        return
                    }
                #endif
                throw ClientError.invalidInvite
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }

    private func accept() {
        step = .waiting
        guard !store.isDemo, let exchange else { return }
        request = Task {
            do {
                let binding = try await exchange.accept(scopes)
                try Task.checkCancellation()
                try store.add(binding)
                exchange.cancel()
                step = .bound
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }

    private func cancel() {
        request?.cancel()
        exchange?.cancel()
        exchange = nil
        invitation = nil
        scopes = [.sessions]
        busy = false
    }

    private func fail(_ failure: Error) {
        cancel()
        step = .enter
        error = (failure as? ClientError ?? .disconnected).localizedDescription
    }
}

private struct ScanHUD: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var beamProgress: CGFloat = 0
    let cancel: () -> Void

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width * 0.76, 320)
            ZStack {
                Color.black.opacity(0.42).ignoresSafeArea()
                VStack(spacing: 0) {
                    Text("扫描二维码").font(.title3.bold()).foregroundStyle(.white)
                    Text("将 Mac 上的二维码放入框内")
                        .font(.subheadline).foregroundStyle(.white.opacity(0.78)).padding(.top, 7)
                    Spacer(minLength: 22)
                    scanWindow(side: side)
                    Spacer(minLength: 22)
                    Button("取消", action: cancel)
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                        .frame(minWidth: 112, minHeight: 46)
                        .background(.black.opacity(0.42), in: Capsule())
                        .overlay { Capsule().strokeBorder(.white.opacity(0.42)) }
                        .accessibilityIdentifier("pair.cancelScan")
                        .padding(.bottom, max(proxy.safeAreaInsets.bottom, 18))
                }.padding(.top, max(proxy.safeAreaInsets.top, 28))
            }
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 2.1).repeatForever(autoreverses: false)) { beamProgress = 1 }
        }
    }

    private func scanWindow(side: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22).strokeBorder(.white.opacity(0.9), lineWidth: 1.5)
            ScannerCorners().stroke(.white, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            GeometryReader { proxy in
                Rectangle().fill(
                    LinearGradient(
                        colors: [.clear, .white.opacity(0.92), .clear], startPoint: .leading, endPoint: .trailing)
                ).frame(height: 2).shadow(color: .white.opacity(0.9), radius: 8)
                    .offset(y: beamProgress * max(0, proxy.size.height - 4))
            }.clipShape(RoundedRectangle(cornerRadius: 22))
        }
        .frame(width: side, height: side)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("二维码扫描框")
    }
}

private struct ScannerCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let inset: CGFloat = 2
        let length: CGFloat = min(30, rect.width * 0.12)
        var path = Path()
        let left = rect.minX + inset
        let right = rect.maxX - inset
        let top = rect.minY + inset
        let bottom = rect.maxY - inset
        path.move(to: CGPoint(x: left + length, y: top)); path.addLine(to: CGPoint(x: left, y: top)); path.addLine(to: CGPoint(x: left, y: top + length))
        path.move(to: CGPoint(x: right - length, y: top)); path.addLine(to: CGPoint(x: right, y: top)); path.addLine(to: CGPoint(x: right, y: top + length))
        path.move(to: CGPoint(x: left + length, y: bottom)); path.addLine(to: CGPoint(x: left, y: bottom)); path.addLine(to: CGPoint(x: left, y: bottom - length))
        path.move(to: CGPoint(x: right - length, y: bottom)); path.addLine(to: CGPoint(x: right, y: bottom)); path.addLine(to: CGPoint(x: right, y: bottom - length))
        return path
    }
}

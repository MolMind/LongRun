import AppKit
import LongRunCodex
import SwiftUI

struct PairingDialog: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        Group {
            if let error = model.pairingError {
                VStack(alignment: .leading, spacing: 16) {
                    header("无法显示二维码")
                    retry(error)
                }
            } else {
                codeCard
            }
        }
        .task(id: model.pairingInvitation) {
            guard let invitation = model.pairingInvitation else { return }
            await model.refreshWhenExpired(invitation)
        }
    }

    private func header(_ title: String) -> some View {
        HStack {
            Text(title).font(.heading(20))
            Spacer()
            Button { model.home() } label: {
                Image(systemName: "xmark").frame(width: 26, height: 26)
            }.buttonStyle(.plain).accessibilityLabel("关闭")
        }
    }

    private var codeCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.white)
                .shadow(color: .black.opacity(0.2), radius: 26, y: 12)
            if let image = model.pairingImage {
                Image(nsImage: image).interpolation(.none).resizable()
                    .frame(width: 244, height: 244)
                    .accessibilityLabel("iPhone 配对二维码")
            } else {
                ProgressView().controlSize(.small).colorScheme(.light).accessibilityLabel("正在生成二维码")
            }
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.black.opacity(0.17), lineWidth: 1)
                .padding(6)
            ForEach(0..<4, id: \.self) { corner in
                Path { path in
                    path.move(to: CGPoint(x: 42, y: 7))
                    path.addArc(tangent1End: CGPoint(x: 7, y: 7),
                                tangent2End: CGPoint(x: 7, y: 42), radius: 17)
                    path.addLine(to: CGPoint(x: 7, y: 42))
                }
                .stroke(Color(white: 0.12), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(90 * Double(corner)))
            }
        }
        .frame(width: 280, height: 280)
        .accessibilityAction(.escape) { model.home() }
    }

    private func retry(_ error: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(error).font(.label(14)).foregroundStyle(Color.danger).fixedSize(horizontal: false, vertical: true)
            Pill("重新生成二维码", "qrcode", .primary, large: true) { model.preparePairingForUI() }
                .disabled(model.busy != nil)
        }
    }
}

struct PhoneList: View {
    @ObservedObject var model: PanelModel
    @State private var selected: PairedPhone?

    var body: some View {
        let computer = HostRelayIdentity.computer
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer").font(.system(size: 21)).frame(width: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text(computer.name).font(.heading(14)).lineLimit(1).longTip(computer.name)
                    Text(computer.model + " · " + computer.system).font(.label(12)).foregroundStyle(Color.muted)
                }
            }
            if model.pairedPhones.isEmpty {
                Text("暂无已配对的 iPhone").foregroundStyle(Color.muted).frame(maxWidth: .infinity).padding(.vertical, 16)
            } else {
                FittingList(cap: 235) {
                    VStack(spacing: 8) {
                        ForEach(model.pairedPhones) { phone in
                            Card {
                                HStack(spacing: 9) {
                                    Image(systemName: "iphone").font(.system(size: 22)).frame(width: 26)
                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack(spacing: 6) {
                                            Text(phone.device.name).font(.heading(14)).lineLimit(1).longTip(phone.device.name)
                                            Text(phone.pendingRemoval ? "断开中" : phone.connected ? "在线" : "离线")
                                                .font(.label(11))
                                                .foregroundStyle(phone.connected ? Color.brand : Color.muted).fixedSize()
                                        }
                                        Text(phone.device.model + " · " + phone.device.system)
                                            .font(.label(12)).foregroundStyle(Color.muted)
                                        HStack(spacing: 6) {
                                            Text(phone.phoneID.prefix(8)).monospaced()
                                            if let date = phone.lastConnected, !phone.connected {
                                                Text(date, format: .dateTime.month().day().hour().minute())
                                            }
                                            if !phone.managed && !phone.pendingRemoval { Text("只读") }
                                        }.font(.label(11)).foregroundStyle(Color.muted)
                                    }
                                    Spacer(minLength: 0)
                                    Pill("断开", nil, .danger) { selected = phone }
                                        .disabled(phone.pendingRemoval)
                                        .accessibilityLabel("断开 " + phone.device.name)
                                }.padding(.vertical, 12)
                            }
                        }
                    }
                }
            }
            Pill("扫码连接", "qrcode", .primary, large: true) {
                model.home()
                model.openPairing()
            }
        }
        .alert(item: $selected) { phone in
            Alert(title: Text("断开与 \(phone.device.name) 的配对？"),
                  message: Text("\(phone.device.model) · \(phone.phoneID.prefix(8))\n再次连接需要重新扫码。"),
                  primaryButton: .destructive(Text("断开")) { model.disconnectPhone(phone.id) },
                  secondaryButton: .cancel(Text("取消")))
        }
    }
}

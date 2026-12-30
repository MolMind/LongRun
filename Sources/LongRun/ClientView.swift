import AppKit
import LongRunCore
import SwiftUI

struct ClientView: View {
    @ObservedObject var model: PanelModel
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var navigation
    var highContrast = false
    var body: some View {
        ZStack {
            GeometryReader { geometry in
                let compact = geometry.size.width < 980
                HStack(spacing: 0) {
                    rail(short: geometry.size.height < 640).frame(width: compact ? 60 : 72)
                        .padding(.top, 10)
                        .background(Color.sidebar, in: RoundedRectangle(cornerRadius: 24))
                        .padding(.top, 32).padding([.leading, .bottom], 8)
                    if model.page == .pools {
                        AccountLane(
                            model: model, pool: nil, accounts: model.poolAccounts.filter { $0.poolID == nil },
                            filtered: !model.search.isEmpty || model.accountFilter != .all
                        )
                        .frame(width: min(280, max(202, geometry.size.width * 0.224)))
                        .padding(.leading, 9).padding(.top, 32).padding(.bottom, 8)
                    }
                    main
                        .padding(.horizontal, compact ? 12 : 20)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }.accountWorkspace(model)
                    .environment(\.shortWindow, geometry.size.height < 620)
            }.disabled(model.current != .home || model.busy != nil)
                .accessibilityHidden(model.current != .home || model.busy != nil)
            if model.current != .home && model.busy != PanelModel.webLoginTitle {
                Color.black.opacity(0.35).ignoresSafeArea()
                    .onTapGesture {
                        if model.showingPairingCode && model.busy == nil { model.home() }
                    }
                ClientDialog(model: model)
                    .id(model.current)
                    .disabled(model.busy != nil).accessibilityHidden(model.busy != nil)
            }
            if let busy = model.busy, !model.showingPairingCode {
                if busy == PanelModel.webLoginTitle {
                    Color.black.opacity(0.35)
                    LoginProgress(presenter: model.webLogin) { model.cancelWebLogin() }
                } else {
                    Color.black.opacity(0.12)
                    HStack(spacing: 14) {
                        ProgressView().controlSize(.small)
                        Text(busy)
                    }.padding(24).background(Color.surface, in: RoundedRectangle(cornerRadius: 16))
                }
            } else if let message = model.message {
                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        Text(message).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        if model.showingUndo, model.lastMove != nil && model.current == .home {
                            Button("撤销移动") { model.undoMove() }.longTip("撤销最近一次账号移动 ⌘Z").buttonStyle(.plain)
                                .fontWeight(.semibold).underline()
                        }
                        Button {
                            model.message = nil
                        } label: {
                            Image(systemName: "xmark").font(.system(size: 11, weight: .medium))
                        }.buttonStyle(.plain).accessibilityLabel("关闭提示")
                    }.font(.label(13)).foregroundStyle(Color.inverse)
                        .padding(.horizontal, 18).padding(.vertical, 12)
                        .background(Color.ink, in: RoundedRectangle(cornerRadius: 18))
                        .shadow(color: Color.black.opacity(0.13), radius: 10, y: 4)
                        .frame(maxWidth: 560)
                }.padding(.bottom, 22)
            }
        }
        .scrollIndicators(.hidden)
        .operationLayer(model)
        .tipLayer(disabled: model.motion.item != nil || model.busy != nil || model.operationMenu != nil)
        .font(.system(size: 13)).foregroundStyle(Color.ink).tint(Color.brand)
        .environment(\.longRunContrast, highContrast || contrast == .increased)
        .frame(minWidth: 860, minHeight: 540)
        .background(model.page == .statistics ? Color.adaptive(0xF4F6FA, 0x131416) : Color.paper)
        .ignoresSafeArea()
        .onExitCommand {
            if model.busy != nil { return }
            if model.operationMenu != nil { model.operationMenu = nil }
            else if model.current != .home {
                model.back()
            } else if !model.search.isEmpty {
                model.search = ""
            } else {
                model.message = nil
            }
        }
    }

    @ViewBuilder private var main: some View {
        switch model.page {
        case .skins: SkinPage(skin: model.skins)
        case .statistics: StatisticsPage(model: model)
        case .tasks: TaskPage(model: model)
        case .accounts: AccountPage(model: model)
        case .pools: PoolPage(model: model)

        }
    }

    private func rail(short: Bool) -> some View {
        VStack(spacing: short ? 3 : 12) {
            BrandMark(size: 38).frame(height: 47).accessibilityLabel("LongRun")
            Spacer(minLength: 12)
            VStack(spacing: 5) {
                destination(short, .tasks, "shield-plus", "守护", "守护任务", "tasks")
                destination(short, .accounts, "user", "账号", "账号", "accounts")
                destination(short, .pools, "stack-2", "资源池", "资源池", "pools")
                destination(short, .statistics, "chart.bar", "统计", "守护统计", "statistics")
                destination(short, .skins, "paintpalette", "皮肤", "启动皮肤", "skins")
            }
            .padding(.vertical, 10).frame(maxWidth: .infinity)
            .animation(reduceMotion ? nil : .spring(duration: 0.38, bounce: 0.17), value: model.page)
            Spacer()
            if model.demo {
                OperationTrigger(model: model, target: .scenarios) {
                    VStack(spacing: 5) {
                        Icon("app-window", 19)
                        Text("演示").font(.label(12))
                    }
                }
            }
            if !model.demo {
                Button { model.push(.pairedPhones) } label: {
                    Image(systemName: "iphone").font(.system(size: 18)).frame(width: 32, height: 32)
                }.buttonStyle(.plain).frame(width: 52, height: short ? 32 : 38)
                    .longTip("设备管理").accessibilityLabel("设备管理").accessibilityIdentifier("sidebar.phones")
            }
            Button { model.openPairing() } label: {
                Image(systemName: "qrcode").font(.system(size: 18)).frame(width: 32, height: 32)
            }.buttonStyle(.plain).frame(width: 52, height: short ? 32 : 42)
                .longTip("扫码连接 iPhone").accessibilityLabel("扫码连接").accessibilityIdentifier("sidebar.pairing")
            OperationTrigger(model: model, target: .more) {
                Image(systemName: "gearshape").font(.system(size: 18)).frame(width: 32, height: 32)
            }.frame(width: 52, height: short ? 36 : 52).padding(.bottom, 5)
                .accessibilityIdentifier("sidebar.settings")
        }
    }

    private func destination(_ short: Bool, _ page: Page, _ icon: String, _ title: String, _ label: String, _ id: String) -> some View
    {
        let selected = model.page == page
        return Button {
            model.select(page)
        } label: {
            VStack(spacing: 6) {
                if page == .statistics || page == .skins {
                    Image(systemName: icon).font(.system(size: 18, weight: selected ? .semibold : .regular)).frame(
                        height: 22)
                } else {
                    Icon(icon, 22, weight: selected ? 2.1 : 1.85)
                }
                Text(title).font(selected ? .heading(12) : .label(12))
            }.frame(width: 52, height: short ? 50 : 64).contentShape(Rectangle())
                .foregroundStyle(selected ? Color.brand : .muted)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 16).fill(Color.track)
                            .matchedGeometryEffect(id: "selection", in: navigation).allowsHitTesting(false)
                    }
                }
        }.buttonStyle(.plain).accessibilityLabel(label).longTip(
            label + "  ⌘" + String((Page.allCases.firstIndex(of: page) ?? 0) + 1)
        )
        .accessibilityIdentifier("sidebar." + id).accessibilityAddTraits(selected ? .isSelected : [])
    }

}

struct EmptyBlock: View {
    let icon: String
    let title: String
    var body: some View {
        VStack(spacing: 12) {
            Icon(icon, 30).foregroundStyle(Color.ink).frame(width: 60, height: 60)
                .modifier(Surface(radius: 19))
            Text(title).font(.heading(18)).padding(.top, 4)
        }.padding(.vertical, 40).frame(maxWidth: .infinity)
    }
}

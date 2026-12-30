import AppKit
import SwiftUI

extension PanelModel {
    var canApplyUpdate: Bool {
        window == nil && journal.state.guards.isEmpty && activeAPIs.isEmpty && busy == nil
    }

    // The lower-left card overlaps dialog content in compact windows.
    var allowsOptionalUpdateCard: Bool { current == .home && operationMenu != .more }
}

struct UpdateOverlay: ViewModifier {
    @ObservedObject var updates: ClientUpdate
    @ObservedObject var model: PanelModel

    private var canApply: Bool { model.canApplyUpdate }
    @State private var confirmingRestart = false
    private var blocked: Bool { updates.phase == .installing || updates.required }

    func body(content: Content) -> some View {
        content.disabled(blocked).allowsHitTesting(!blocked).accessibilityHidden(blocked)
            .overlay(alignment: .bottomLeading) {
                if updates.phase.showsCard(required: updates.required) && (blocked || model.allowsOptionalUpdateCard) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text(updates.required ? "必须更新 LongRun" : "LongRun 更新").font(.heading(14))
                            Spacer()
                            if !updates.required && failed {
                                Button("关闭", action: updates.dismiss)
                                    .buttonStyle(.plain).foregroundStyle(Color.muted)
                                    .accessibilityLabel("关闭更新提示")
                            }
                        }
                        Text(detail).font(.label(12)).foregroundStyle(Color.muted)
                            .fixedSize(horizontal: false, vertical: true)
                        progress
                        actions
                    }
                    .padding(14).frame(width: 288)
                    .background(Color.surface, in: RoundedRectangle(cornerRadius: 17))
                    .overlay { RoundedRectangle(cornerRadius: 17).strokeBorder(Color.muted.opacity(0.22)) }
                    .shadow(color: .black.opacity(0.18), radius: 13, y: 5)
                    .padding(.leading, 88).padding(.bottom, 16)
                    .accessibilityIdentifier("client.update")
                }
            }
    }

    private var failed: Bool {
        if case .failed = updates.phase { return true }
        return false
    }

    private var detail: String {
        switch updates.phase {
        case .idle: ""
        case .checking: "正在检查新版本…"
        case .downloading(let fraction):
            "正在下载 \(updates.release?.version ?? "") · \(fraction.formatted(.percent.precision(.fractionLength(0))))"
        case .verifying: "正在验证安装包…"
        case .ready:
            if model.busy != nil { "新版本已就绪，正在等待当前操作完成。" }
            else if canApply { "\(updates.release?.version ?? "") 已就绪，重启后生效。" }
            else { "更新会暂时中断守护和 API 服务。请在方便时重启。" }
        case .installing: "正在安装新版本…"
        case .failed(let reason): reason
        }
    }

    @ViewBuilder private var progress: some View {
        switch updates.phase {
        case .downloading(let fraction):
            ProgressView(value: fraction).accessibilityLabel("更新下载进度").tint(Color.brand)
        case .checking, .verifying, .installing:
            ProgressView().controlSize(.small).accessibilityLabel(detail)
        default: EmptyView()
        }
    }

    @ViewBuilder private var actions: some View {
        if updates.phase == .ready {
            Button("重启更新") {
                if canApply { updates.install() } else { confirmingRestart = true }
            }.buttonStyle(.borderedProminent)
                .tint(Color.brand).disabled(model.busy != nil)
                .confirmationDialog("重启将暂时中断守护和 API 服务", isPresented: $confirmingRestart, titleVisibility: .visible) {
                    Button("确认重启更新") { if model.busy == nil { updates.install() } }
                    Button("取消", role: .cancel) {}
                }
        } else if failed {
            HStack {
                Button("重试") { updates.check() }
                if let archive = updates.release?.archive {
                    Link("下载 DMG", destination: archive)
                }
            }
        }
    }
}

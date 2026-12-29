import SwiftUI
import LongRunCore

enum OperationTarget: Hashable {
    case pool(UUID), account(UUID), more, scenarios, tasks, accounts

    var hint: String {
        switch self {
        case .pool: "管理资源池"
        case .account: "管理账号"
        case .more: "更多选项"
        case .scenarios: "切换演示场景"
        case .tasks: "筛选守护任务"
        case .accounts: "筛选池内账号"
        }
    }
}

extension PanelModel {
    func operations(for target: OperationTarget) -> [OperationTip] {
        switch target {
        case .more: return demo ? [.quit] : [.notify, .quit]
        case .scenarios: return demo ? DemoScenario.allCases.map(OperationTip.scene) : []
        case .tasks: return TaskFilter.allCases.map(OperationTip.tasks)
        case .accounts: return AccountFilter.allCases.map(OperationTip.accounts)
        case .pool(let id):
            return book.pool(id) == nil ? [] : [.renamePool, .deletePool]
        case .account(let id):
            guard let profile = book.accounts.first(where: { $0.id == id }) else { return [] }
            if profile.source == .linkedCodex { return [.webLogin, .removeAccount] }
            if profile.source == nil && !profile.needsLogin && canSelectMain(profile) {
                return [.switchMain, .removeAccount]
            }
            return (profile.needsLogin && profile.source == nil ? [.signIn] : []) + [.removeAccount]
        }
    }

    func checked(_ action: OperationTip) -> Bool {
        switch action {
        case .scene(let choice): scenario == choice
        case .tasks(let choice): taskFilter == choice
        case .accounts(let choice): accountFilter == choice
        default: false
        }
    }

    func moveOperation(_ direction: Int) {
        guard let target = operationMenu else { return }
        let actions = operations(for: target)
        guard !actions.isEmpty else { return }
        if let position = actions.firstIndex(where: { $0 == operationSelection }) {
            operationSelection = actions[(position + direction + actions.count) % actions.count]
        } else {
            operationSelection = direction < 0 ? actions.last : actions.first
        }
    }

    func runOperation(_ operation: OperationTip, on target: OperationTarget) {
        guard operationMenu == target, current == .home, busy == nil, operations(for: target).contains(operation)
        else { return }
        operationMenu = nil
        switch target {
        case .more:
            if operation == .notify { requestNotifications?() }
            if operation == .quit { NSApp.terminate(nil) }
        case .scenarios:
            if case .scene(let scene) = operation { load(scene) }
        case .tasks:
            if case .tasks(let filter) = operation { taskFilter = filter }
        case .accounts:
            if case .accounts(let filter) = operation { accountFilter = filter }
        case .pool(let id):
            guard let pool = book.pool(id) else { return }
            if operation == .renamePool { editPool(pool) } else if operation == .deletePool { push(.deletePool(id)) }
        case .account(let id):
            guard let profile = book.accounts.first(where: { $0.id == id }) else { return }
            switch operation {
            case .signIn, .webLogin: signIn(existing: profile)
            case .switchMain: switchMainManually(profile)
            case .removeAccount: push(.remove(id))
            default: break
            }
        }
    }
}

private struct OperationAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

struct OperationTrigger<Label: View>: View {
    @ObservedObject var model: PanelModel
    let target: OperationTarget
    @ViewBuilder let label: () -> Label

    var body: some View {
        let open = model.operationMenu == target
        Button {
            model.operationMenu = open ? nil : target
        } label: {
            label().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .longTip(model.operationMenu == nil ? target.hint : "")
        .accessibilityLabel(target.hint)
        .anchorPreference(key: OperationAnchor.self, value: .bounds) { open ? $0 : nil }
    }
}

struct OperationButton: View {
    @ObservedObject var model: PanelModel
    let target: OperationTarget
    let name: String
    @State private var hovered = false

    var body: some View {
        let open = model.operationMenu == target
        OperationTrigger(model: model, target: target) {
            Icon("dots", 18).frame(width: 28, height: 28)
                .foregroundStyle(open || hovered ? Color.inverse : Color.muted)
                .background(open || hovered ? Color.ink : Color.surface, in: Circle())
                .contentShape(Circle())
        }
        .onHover { hovered = $0 }
        .accessibilityLabel("管理" + name)
    }
}

private struct Operations: View {
    @ObservedObject var model: PanelModel
    let target: OperationTarget
    @ViewBuilder var body: some View {
        let actions = model.operations(for: target)
        Group {
            if target == .scenarios {
                // Two short columns also fit the smallest management window.
                LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 2) {
                    ForEach(actions, id: \.self) { row($0) }
                }.frame(width: 278)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(actions, id: \.self) { row($0) }
                }.frame(width: 142)
            }
        }
        .padding(6)
        .modifier(Surface(radius: 16))
        .shadow(color: .black.opacity(0.14), radius: 15, y: 6)
        .accessibilityElement(children: .contain).accessibilityAddTraits(.isModal)
    }

    private func row(_ action: OperationTip) -> some View {
        let active = model.operationSelection == action
        let danger = action == .deletePool || action == .removeAccount
        let checked = model.checked(action)
        return Button {
            model.runOperation(action, on: target)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: action.symbol).font(.system(size: 13, weight: .medium)).frame(width: 17)
                    .opacity(action.symbol == "checkmark" && !checked ? 0 : 1)
                Text(action.title).font(.label(13)).lineLimit(1).minimumScaleFactor(0.9)
                Spacer(minLength: 0)
            }.foregroundStyle(danger ? Color.danger : Color.ink)
                .padding(.horizontal, 10).frame(height: 34)
                .background(
                    active ? (danger ? Color.danger.opacity(0.09) : Color.subtle) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 10)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside {
                model.operationSelection = action
            } else if model.operationSelection == action {
                model.operationSelection = nil
            }
        }
        .accessibilityHint(action.text).accessibilityAddTraits(checked ? .isSelected : [])
    }
}

extension View {
    /// Present once, outside the scrolling board, so the final row can open upward.
    func operationLayer(_ model: PanelModel) -> some View {
        overlayPreferenceValue(OperationAnchor.self) { anchor in
            if let anchor, let target = model.operationMenu {
                GeometryReader { geometry in
                    let bounds = geometry[anchor]
                    Button {
                        model.operationMenu = nil
                    } label: {
                        Color.clear.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityHidden(true)
                    TipPlacement(target: bounds) {
                        Operations(model: model, target: target).id(target)
                    }
                }
            }
        }
    }
}

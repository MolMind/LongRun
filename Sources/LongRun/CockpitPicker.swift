import SwiftUI
import LongRunCore
import LongRunCodex

struct ProfileChoice: Hashable, Identifiable {
    let profile: Profile
    var id: UUID { profile.id }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension PanelModel {
    func chooseCockpit() {
        guard !demo, current == .credentials else { return }
        perform("正在读取 Cockpit 账号") { [self] in
            do {
                let rows = try await Task.detached { try Cockpit.load() }.value
                guard current == .credentials else { return }
                guard !rows.isEmpty else { flash("Cockpit Tools 中没有 Codex 账号"); return }
                push(.cockpit(rows.map(ProfileChoice.init)))
            } catch { flash("无法读取本机 Cockpit Tools 的 Codex 账号清单") }
        }
    }

    func importSelection(_ ids: Set<UUID>) {
        guard !demo, busy == nil, case .cockpit(let choices) = current else { return }
        let rows = choices.map(\.profile).filter { ids.contains($0.id) }
        guard !rows.isEmpty else { return }
        do {
            let added = try commit { $0.importCockpit(rows) }
            select(.accounts)
            flash("新增 \(added) 个账号，更新 \(rows.count - added) 个账号快照")
        } catch { failure(error) }
    }
}

struct CockpitPicker: View {
    @ObservedObject var model: PanelModel
    let choices: [ProfileChoice]
    @State private var selected = Set<UUID>()

    var body: some View {
        HStack {
            Button(selected.count == choices.count ? "取消全选" : "全选") {
                selected = selected.count == choices.count ? [] : Set(choices.map(\.id))
            }.buttonStyle(.plain)
            Spacer()
            Text("已选 \(selected.count) / \(choices.count)").foregroundStyle(Color.muted)
        }.padding(.bottom, 10)
        FittingList(cap: 255) {
            VStack(spacing: 4) {
                ForEach(choices) { choice in
                    let row = choice.profile
                    let email = row.email ?? row.name
                    Toggle(isOn: Binding(get: { selected.contains(choice.id) }, set: { enabled in
                        if enabled { selected.insert(choice.id) } else { selected.remove(choice.id) }
                    })) {
                        HStack {
                            Text(email).lineLimit(1).truncationMode(.middle).longTip(email)
                            Spacer(minLength: 4)
                            if model.book.cockpitIndex(row) != nil { MutedLabel("已添加") }
                            if let plan = row.subscription.plan { MutedLabel(plan) }
                        }
                    }.toggleStyle(.checkbox).padding(.horizontal, 10).frame(height: 33)
                        .background(Color.sidebar, in: RoundedRectangle(cornerRadius: 9))
                }
            }
        }
        Text("仅导入所选账号与快照。首次启动需登录 Codex。")
            .font(.label(12)).foregroundStyle(Color.muted).padding(.top, 12)
        HStack {
            Pill("取消", large: true) { model.back() }
            Pill("导入所选", nil, .primary, large: true) { model.importSelection(selected) }
                .disabled(selected.isEmpty)
        }.padding(.top, 14)
    }
}

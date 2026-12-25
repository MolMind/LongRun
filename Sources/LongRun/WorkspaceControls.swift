import SwiftUI
import LongRunCore

extension PanelModel {
    var nextReset: (profile: Profile, date: Date)? {
        profiles.compactMap { profile -> (profile: Profile, date: Date)? in
            guard let reset = profile.current(at: now)?.windows.compactMap(\.reset).min() else { return nil }
            return (profile, reset)
        }.min { $0.date < $1.date }
    }

    func searchText(_ value: String) -> Text {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return Text(value) }
        var result = AttributedString(value)
        var start = result.startIndex
        while start < result.endIndex,
            let match = result[start...].range(of: query, options: .caseInsensitive, locale: .current),
            !match.isEmpty
        {
            result[match].backgroundColor = Color.brand.opacity(0.16)
            result[match].foregroundColor = Color.brand
            start = match.upperBound
        }
        return Text(result)
    }

    func openAccount(_ profile: Profile) {
        push(.quota(profile.id))
    }
}

struct ResetTile: View {
    @ObservedObject var model: PanelModel
    let profile: Profile
    let date: Date
    var body: some View {
        Button {
            model.openAccount(profile)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: "clock.arrow.circlepath").font(.system(size: 14, weight: .medium))
                    Text("下次重置").font(.heading(15))
                    Spacer()
                    Icon("arrow-up-right", 17)
                }.foregroundStyle(Color.brand)
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.clock(date)).font(.figure(32, .semibold)).tracking(-0.8)
                            .lineLimit(1).minimumScaleFactor(0.56)
                        Text(profile.displayName).font(.label(13)).foregroundStyle(Color.muted).lineLimit(1)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(maxWidth: .infinity).frame(height: 1)
                }.padding(.top, 13)
            }.padding(.horizontal, 18).frame(maxWidth: .infinity, minHeight: 133, alignment: .leading)
                .background {
                    Color.clear
                    GeometryReader { proxy in
                        Ribbon().frame(width: min(340, proxy.size.width * 0.62), height: 82)
                            .mask(
                                LinearGradient(
                                    colors: [.clear, .black],
                                    startPoint: UnitPoint(x: 0.18, y: 0.5), endPoint: UnitPoint(x: 0.63, y: 0.5))
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .modifier(Surface())
        }.buttonStyle(.plain).longTip("查看「\(profile.displayName)」各窗口剩余额度")
    }
}

struct SearchBox: View {
    @ObservedObject var model: PanelModel
    let placeholder: String
    @FocusState private var focused: Bool
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(focused ? Color.brand : .caption)
            TextField(placeholder, text: $model.search)
                .textFieldStyle(.plain).focused($focused).accessibilityLabel(placeholder)
            if !model.search.isEmpty {
                Button {
                    model.search = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Color.muted)
                }.buttonStyle(.plain).accessibilityLabel("清除搜索")
            }
        }.padding(.horizontal, 14).frame(height: 36)
            .modifier(Surface(radius: 18))
            .overlay {
                if focused { Capsule().strokeBorder(Color.brand, lineWidth: 1.5) }
            }
            .contentShape(Rectangle()).onTapGesture { focused = true }
            .onChange(of: model.lastMove) { _, move in
                // End the field edit so ⌘Z undoes a drop even with a query in place.
                if move != nil { focused = false }
            }
    }
}

struct ModeSwitch<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        HStack(spacing: 2) { content() }.padding(3)
            .background(Color.sidebar, in: Capsule())
    }
}

struct ModeButton: View {
    let title: String
    var symbol: String? = nil
    let selected: Bool
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol).font(.system(size: 13)) }
                Text(title).font(selected ? .heading(14) : .label(14))
            }.fixedSize().padding(.horizontal, 13).frame(height: 30)
                .foregroundStyle(selected ? Color.brand : .muted)
                .background {
                    if selected {
                        Capsule()
                            .fill(Color.surface).shadow(color: .sheen, radius: 2, y: 1)
                    }
                }
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct BoardHeader<Controls: View>: View {
    @ViewBuilder let controls: () -> Controls
    var body: some View {
        HStack(spacing: 4) {
            controls()
        }.frame(height: 46).padding(.top, 38).padding(.bottom, 13)
    }
}

struct FilterMenu: View {
    @ObservedObject var model: PanelModel
    let target: OperationTarget
    var body: some View {
        let filteringTasks = target == .tasks
        let value = filteringTasks ? model.taskFilter.rawValue : model.accountFilter.rawValue
        let selected = filteringTasks ? model.taskFilter != .all : model.accountFilter != .all
        OperationTrigger(model: model, target: target) {
            HStack(spacing: 7) {
                Image(systemName: "line.3.horizontal.decrease")
                Text(selected ? value : "筛选").font(.label(14))
            }.fixedSize().padding(.horizontal, 15).frame(height: 35)
                .modifier(Surface(fill: selected ? .subtle : .surface, radius: 18))
        }.accessibilityLabel("筛选 · " + value)
    }
}

struct BoardLane<Heading: View, Content: View>: View {
    @ViewBuilder let heading: () -> Heading
    @ViewBuilder let content: () -> Content
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) { heading() }
                .font(.heading(16)).padding(.horizontal, 7).frame(height: 36)
            content()
        }.padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color.sidebar, in: RoundedRectangle(cornerRadius: 23, style: .continuous))
    }
}

struct WindowGauge: View {
    let window: QuotaWindow
    var compact = false
    private var label: String {
        if window.title == "周额度" { return "本周剩余" }
        if window.title == "额度窗口" { return "剩余额度" }
        return (window.title.hasSuffix("额度") ? String(window.title.dropLast(2)) : window.title) + "剩余"
    }
    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 3) {
                Text(label).font(.system(size: 12)).foregroundStyle(Color.muted).lineLimit(1)
                    .longTip(window.title)
                Spacer(minLength: 0)
                if compact {
                    QuotaBar(percent: window.remaining, width: 58, compact: true)
                } else {
                    Text(QuotaBar(percent: window.remaining).value).font(.figure(14, .semibold)).fixedSize()
                }
            }
            if !compact { QuotaTrack(percent: window.remaining).frame(height: 6) }
        }.accessibilityElement(children: .combine)
    }
}

struct LaneCount: View {
    var count: Int
    var color: Color
    var body: some View {
        Text("\(count)").font(.figure(12, .semibold)).fixedSize().foregroundStyle(color)
            .padding(.horizontal, 6).frame(minWidth: 22, minHeight: 22)
            .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
    }
}

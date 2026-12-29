import SwiftUI

struct SkinPage: View {
    @ObservedObject var skin: LaunchSkin
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showPrivacy = false
    @State private var hovered: String?
    @ObservedObject private var library: SkinLibrary
    init(skin: LaunchSkin) {
        self.skin = skin
        self.library = skin.library
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if skin.showingDetails, let item = skin.selectedItem {
                detail(item)
            } else {
                gallery
            }
        }
        .task { await library.refresh() }
        .onDisappear { skin.showingDetails = false }
        .onExitCommand { skin.showingDetails = false }
        .alert("无法加载启动动画", isPresented: $skin.unavailable) {
            Button("好", role: .cancel) {}
        } message: {
            Text(skin.selection == .video ? "启动视频无法播放，请重新安装这款皮肤。" : "请重新安装这款皮肤，并确认当前设备支持 Metal。")
        }
    }

    @ViewBuilder private var gallery: some View {
        BoardHeader {
            Text("启动皮肤").font(.heading(20))
            Spacer()
            Button {
                showPrivacy.toggle()
            } label: {
                Label("使用统计", systemImage: "chart.bar").font(.label(13))
            }.buttonStyle(.plain).foregroundStyle(Color.muted)
                .popover(isPresented: $showPrivacy) {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle("分享匿名使用统计", isOn: Binding(get: { library.sharesUsage }, set: library.setSharing))
                            .toggleStyle(.switch)
                        Text(
                            "默认开启。开启后向 " + (library.endpointHost)
                                + " 发送 LongRun 启动及皮肤安装、更新、预览、应用、播放、卸载事件，仅包含版本和相关皮肤 ID。")
                        Text("不含账号、设备标识或会话内容。关闭后停止发送，已汇总的次数保留最多 90 天。")
                    }.font(.label(13)).fixedSize(horizontal: false, vertical: true).padding(18).frame(width: 320)
                }
            if library.refreshing {
                ProgressView().controlSize(.small)
            } else {
                Button {
                    Task { await library.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }.buttonStyle(.plain).accessibilityLabel("刷新皮肤")
            }
        }
        if let note = library.notice { Text(note).font(.label(13)).foregroundStyle(Color.muted).padding(.bottom, 12) }
        if library.items.isEmpty && !library.refreshing {
            ContentUnavailableView("暂无可用皮肤", systemImage: "photo.on.rectangle", description: Text("请稍后刷新列表"))
        }
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 18)], spacing: 20) {
                ForEach(library.items) { item in
                    Button {
                        hovered = nil
                        skin.openID(item.id)
                    } label: {
                        VStack(spacing: 0) {
                            cover(item)
                            HStack(spacing: 9) {
                                Text(item.name).font(.heading(16))
                                Text(item.edition).font(.label(13)).foregroundStyle(Color.muted)
                                Spacer()
                                if skin.activeID == item.id {
                                    activeBadge
                                } else if let value = library.progress[item.id] {
                                    ProgressView(value: value).frame(width: 48)
                                } else if let local = library.installed[item.id] {
                                    Text(local.version < item.version ? "可更新" : "已安装").font(.label(12)).foregroundStyle(
                                        Color.muted)
                                } else {
                                    Image(systemName: "icloud.and.arrow.down").foregroundStyle(Color.caption)
                                }
                                Image(systemName: "chevron.right").font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Color.caption)
                            }.lineLimit(1).padding(16)
                        }
                        .background(hovered == item.id ? Color.track : Color.sidebar)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { inside in hovered = inside ? item.id : nil }
                    .accessibilityIdentifier("skins.card." + item.id)
                    .accessibilityHint("查看皮肤详情")
                }
            }.padding(.bottom, 16)
        }
    }

    private var activeBadge: some View {
        Label("使用中", systemImage: "checkmark.circle.fill").font(.label(13)).foregroundStyle(Color.live)
    }

    @ViewBuilder private func detail(_ item: SkinItem) -> some View {
        let local = library.installed[item.id]
        let busy = library.progress[item.id] != nil
        BoardHeader {
            Button {
                skin.showingDetails = false
            } label: {
                Image(systemName: "chevron.left").font(.system(size: 15, weight: .semibold))
                    .frame(width: 32, height: 32).background(Color.subtle, in: Circle())
            }.buttonStyle(.plain).accessibilityLabel("返回皮肤列表").accessibilityIdentifier("skins.back")
            Text(item.name).font(.heading(20)).lineLimit(1).padding(.horizontal, 8)
            if skin.activeID == item.id { activeBadge }
            Spacer()
            if local != nil {
                Pill("预览") { skin.preview() }.accessibilityIdentifier("skins.preview")
                Pill(skin.activeID == item.id ? "恢复默认" : "一键应用", nil, .primary) {
                    skin.apply()
                }.accessibilityIdentifier("skins.apply")
            } else if !busy {
                Pill("下载安装", nil, .primary) { library.install(item) }.accessibilityIdentifier("skins.install")
            }
        }
        GeometryReader { proxy in
            ScrollView {
                HStack(alignment: .top, spacing: 24) {
                    Button {
                        skin.preview()
                    } label: {
                        cover(item)
                            .overlay(alignment: .bottomLeading) {
                                if local != nil {
                                    Image(systemName: "play.fill").font(.system(size: 14)).foregroundStyle(.white)
                                        .frame(width: 38, height: 38).background(.black.opacity(0.48), in: Circle())
                                        .padding(16)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }.buttonStyle(.plain).disabled(local == nil).accessibilityLabel("预览" + item.name)
                    VStack(alignment: .leading, spacing: 24) {
                        if let value = library.progress[item.id] {
                            HStack {
                                ProgressView(value: value); Button("取消") { library.cancel(item.id) }.buttonStyle(.plain)
                            }
                        } else {
                            HStack {
                                Text(
                                    "v\(local?.version ?? item.version) · "
                                        + ByteCountFormatter.string(
                                            fromByteCount: Int64(local?.size ?? item.size), countStyle: .file)
                                ).foregroundStyle(Color.muted)
                                Spacer()
                                if let local {
                                    if local.version < item.version { Button("更新") { library.install(item) } }
                                    Button("卸载", role: .destructive) { skin.uninstall() }
                                }
                            }.font(.label(13)).buttonStyle(.plain)
                        }
                        if let note = library.notice { Text(note).font(.label(13)).foregroundStyle(Color.muted) }
                        settings(item)
                        Text(reduceMotion ? "已开启减少动态效果，仅支持手动预览。" : "保持 LongRun 运行，启动 Codex 时自动播放。点击画面即可跳过。")
                            .font(.label(13)).foregroundStyle(Color.caption)
                            .lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                    }.frame(width: max(256, proxy.size.width * 0.29)).padding(.top, 4)
                }.padding(.bottom, 16)
            }
        }
    }

    private func cover(_ item: SkinItem) -> some View {
        Color.subtle.aspectRatio(16.0 / 9, contentMode: .fit).overlay {
            GeometryReader { area in
                let width = area.size.width
                SkinPoster(library: library, item: item, size: area.size)
                if item.template == .dragon {
                    VStack(alignment: .leading, spacing: width * 0.01) {
                        Text("Codex").font(.system(size: width * 0.075, weight: .bold)).tracking(-width * 0.002)
                        Text(verbatim: skin.subtitle(item.id)).font(.system(size: width * 0.021))
                            .tracking(width * 0.002).lineLimit(1).minimumScaleFactor(0.75)
                    }.foregroundStyle(.white).frame(width: width * 0.37, height: area.size.height, alignment: .leading)
                        .padding(.leading, width * 0.075)
                }
            }
        }.clipped().accessibilityHidden(true)
    }

    private func settings(_ item: SkinItem) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            switch skin.selection {
            case .video:
                Text("启动动画").font(.heading(15))
                Text(item.edition).font(.label(14)).foregroundStyle(Color.muted)
            case .iMiss:
                Text("雪中手写").font(.heading(15))
                Text("I Miss ♡ · 银白线稿 · 星瞳上色").font(.label(14)).foregroundStyle(Color.muted)
            case .meadow, .daisy:
                let lines = skin.selection == .meadow ? SkinTheme.meadowLines : SkinTheme.daisyLines
                Text(skin.selection == .meadow ? "场景题词" : "漫画对白").font(.heading(15))
                Text(lines.first).font(.label(14)).foregroundStyle(Color.muted)
                Text(lines.second).font(.heading(14))
            case .crows:
                Text("鸦群转场").font(.heading(15))
                Text("血月回眸 · 群鸦掠过 · 结印").font(.label(14)).foregroundStyle(Color.muted)
            case .limitless:
                Text("术式特效").font(.heading(15))
                Text("六眼觉醒 · 苍与赫汇聚 · 虚式「茈」").font(.label(14)).foregroundStyle(Color.muted)
            case .eyes:
                Text("瞳术特效").font(.heading(15))
                Text("写轮眼 · 六勾玉轮回眼").font(.label(14)).foregroundStyle(Color.muted)
            case .eclipse:
                Text("场景对白").font(.heading(15))
                Text(SkinTheme.daylightLine).font(.label(14)).foregroundStyle(Color.muted)
                Text(SkinTheme.midnightLine).font(.heading(14))
            case .whale:
                Text("漫画对白").font(.heading(15))
                Text("今天也要温柔一点…").font(.label(14)).foregroundStyle(Color.muted)
                Text("对 Bug 除外！").font(.heading(14))
            case .dragon:
                Text("欢迎语").font(.heading(15))
                TextField(
                    LaunchSkin.greeting,
                    text: Binding(
                        get: { skin.welcome },
                        set: {
                            skin.welcome = String($0.prefix(16))
                        })
                ).textFieldStyle(.plain).font(.label(14)).padding(11)
                    .background(Color.subtle, in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel("欢迎语，最多 16 个字")
            }

            HStack {
                Text("播放速度").font(.heading(15))
                Spacer()
                Text(String(format: "%.1f 秒", item.duration / skin.speed)).font(.figure(13)).foregroundStyle(
                    Color.muted)
            }
            HStack(spacing: 0) {
                ForEach([1.0, 1.25, 1.5], id: \.self) { speed in
                    ModeButton(title: speed.formatted() + "×", selected: skin.speed == speed) {
                        skin.speed = speed
                    }.frame(maxWidth: .infinity)
                }
            }.padding(3).background(Color.subtle, in: Capsule())
        }
    }
}

private struct SkinPoster: View {
    let library: SkinLibrary
    let item: SkinItem
    let size: CGSize
    @State private var image: NSImage?
    var body: some View {
        ZStack {
            if let image = library.installedCover(item) ?? image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "photo").foregroundStyle(Color.caption)
            }
        }.frame(width: size.width, height: size.height, alignment: .top)
            .task(id: item.files["cover"]?.sha256) { image = await library.cover(item) }
    }
}

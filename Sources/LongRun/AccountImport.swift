import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AddMethod: View {
    let title: String
    let icon: String
    let tip: String
    let copyLink: (() -> Void)?
    let action: () -> Void
    @State private var hovered = false

    init(_ title: String, _ icon: String, tip: String = "", copyLink: (() -> Void)? = nil, action: @escaping () -> Void)
    {
        self.title = title
        self.icon = icon
        self.tip = tip
        self.copyLink = copyLink
        self.action = action
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 13) {
                    Image(systemName: icon).font(.system(size: 17, weight: .medium))
                        .frame(width: 33, height: 33).background(Color.surface, in: Circle())
                    Text(title).font(.heading(14))
                    Spacer()
                    if copyLink == nil {
                        Image(systemName: "chevron.right").font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.muted).padding(.trailing, 4)
                    }
                }
                .padding(.horizontal, 12).frame(height: 54).contentShape(Rectangle())
            }
            .buttonStyle(.plain).longTip(tip).accessibilityLabel(title)
            if let copyLink {
                Button(action: copyLink) {
                    Icon("copy", 15).frame(width: 30, height: 30).background(Color.surface, in: Circle())
                }
                .buttonStyle(.plain).longTip("复制授权链接").accessibilityLabel("复制授权链接")
                .accessibilityIdentifier("login.copyLink").padding(.trailing, 12)
            }
        }
        .background(hovered ? Color.track.opacity(0.68) : Color.sidebar, in: RoundedRectangle(cornerRadius: 15))
        .onHover { hovered = $0 }
    }
}

struct ImportKey: View {
    @ObservedObject var model: PanelModel
    let json: Bool
    @State private var input = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 9) {
                Icon("key", 16).foregroundStyle(Color.muted)
                if model.demo {
                    Text("演示凭证").foregroundStyle(Color.muted)
                    Spacer()
                } else {
                    SecureField(json ? "API 令牌或 JSON" : "OpenAI API Key", text: $input)
                        .textFieldStyle(.plain).focused($focused).onSubmit { submit() }
                        .accessibilityLabel(json ? "API 令牌或 JSON" : "API Key")
                        .accessibilityIdentifier("login.key")
                    if json {
                        Button(action: chooseFile) {
                            HStack(spacing: 5) {
                                Image(systemName: "folder")
                                Text("选择文件")
                            }
                            .font(.label(12)).fixedSize()
                            .padding(.horizontal, 11).frame(height: 29)
                            .background(Color.surface, in: Capsule()).contentShape(Capsule())
                        }
                        .buttonStyle(.plain).accessibilityLabel("选择 JSON 文件")
                        .longTip("支持 OPENAI_API_KEY、apiKey 或 token 字段")
                    }
                }
            }
            .padding(.horizontal, 13).frame(height: 46)
            .background(Color.sidebar, in: RoundedRectangle(cornerRadius: 13))
            HStack(spacing: 10) {
                Pill("取消", large: true) { model.back() }
                Pill(model.demo ? "添加演示账号" : "添加", nil, .primary, large: true) { submit() }
                    .disabled(!model.demo && input.isEmpty)
            }
        }
        .onAppear { focused = !model.demo }
        .onDisappear { input = "" }
    }

    private func submit() {
        guard model.busy == nil, model.demo || !input.isEmpty else { return }
        model.addKey(input, json: json)
        input = ""
    }

    private func chooseFile() {
        guard json, !model.demo else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "选择"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard attributes.isRegularFile == true, let count = attributes.fileSize, (1...8192).contains(count)
            else { throw CocoaError(.fileReadCorruptFile) }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: 8193), data.count <= 8192,
                let text = String(data: data, encoding: .utf8)
            else { throw CocoaError(.fileReadCorruptFile) }
            input = text
            focused = true
        } catch { model.flash("请选择不超过 8 KB 的 UTF-8 JSON 文件。") }
    }
}

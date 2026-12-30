import AppKit
import SwiftUI
import LongRunCodex

/// The official server owns the loopback callback. LongRun observes only its
/// completion receipt and never sees a browser cookie or authorization code.
@MainActor final class LoginPresenter: ObservableObject {
    private var filling: Task<Void, Never>?
    @Published private(set) var fillHint: String?
    private var browser: PrivateLogin?
    private var pendingLogin: WebLogin?
    private var url: URL?
    private var paste: (NSPasteboard, Int)?
    @Published private(set) var accountName: String?
    @Published private(set) var copied = false
    @Published private(set) var ready = false
    @Published private(set) var needsBrowser = false
    @Published private(set) var externalBrowser = false

    func present(_ url: URL, copyOnly: Bool, accountName: String? = nil, login: WebLogin? = nil, board: NSPasteboard = .general) -> Bool {
        finish()
        self.accountName = accountName
        self.url = url
        ready = true
        if copyOnly { copyLink(to: board) }
        else {
            pendingLogin = login
            openPrivateWindow()
        }
        // Keep the official callback alive for manual use of the link.
        return true
    }

    func openPrivateWindow() {
        guard let url, browser == nil else { return }
        guard let window = PrivateLogin(), window.open(url) else {
            needsBrowser = true
            fillHint = "无法打开无痕窗口。请检查浏览器自动化权限，或将授权链接粘贴到无痕窗口。"
            return
        }
        browser = window
        needsBrowser = false
        externalBrowser = true
        fillHint = nil
        guard let login = pendingLogin else { return }
        pendingLogin = nil
        fillHint = "正在尝试自动登录，请在网页上完成额外验证或授权确认。"
        filling = Task { [weak self] in
            await window.fill(login, for: url)
            guard !Task.isCancelled else { return }
            self?.fillHint = "如需继续，请在 \(window.name) 的无痕窗口中完成登录。"
        }
    }

    func copyLink(to board: NSPasteboard = .general) {
        guard let url else { return }
        pendingLogin = nil
        filling?.cancel()
        filling = nil
        fillHint = nil
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        board.clearContents()
        copied = board.writeObjects([item])
        if copied { paste = (board, board.changeCount) }
    }

    func finish() {
        pendingLogin = nil
        filling?.cancel()
        filling = nil
        fillHint = nil
        browser?.finish()
        browser = nil
        url = nil
        accountName = nil
        if let (board, change) = paste, board.changeCount == change { board.clearContents() }
        paste = nil
        copied = false
        ready = false
        needsBrowser = false
        externalBrowser = false
    }

}

struct LoginProgress: View {
    @ObservedObject var presenter: LoginPresenter
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                Text(presenter.needsBrowser ? "请用授权链接继续" : presenter.externalBrowser ? "已打开无痕窗口，等待授权" : "等待网页授权")
                    .font(.heading(16))
                Spacer()
                Pill("取消", action: cancel)
            }
            if presenter.ready {
                if let account = presenter.accountName {
                    Text("请为「\(account)」授权").font(.label(13)).lineLimit(2)
                }
                Text(presenter.fillHint ?? (presenter.copied ? "请在无痕窗口中打开授权链接。" : "授权后 LongRun 会自动核对账号。"))
                    .font(.label(12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    if presenter.needsBrowser {
                        Pill("重新打开") { presenter.openPrivateWindow() }
                    }
                    Pill(presenter.copied ? "已复制授权链接" : "复制授权链接", "copy", .primary, large: true) {
                        presenter.copyLink()
                    }
                }
            }
        }.padding(20).frame(width: 388).modifier(Surface(radius: 19))
            .shadow(color: .black.opacity(0.14), radius: 20, y: 6)
    }
}

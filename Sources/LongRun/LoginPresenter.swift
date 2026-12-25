import AppKit
import AuthenticationServices
import SwiftUI

/// The official server owns the loopback callback. LongRun observes only its
/// completion receipt and never sees a browser cookie or authorization code.
@MainActor final class LoginPresenter: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    private var browser: ASWebAuthenticationSession?
    private var generation = UUID()
    private var url: URL?
    private var paste: (NSPasteboard, Int)?
    weak var host: NSWindow?
    @Published private(set) var copied = false
    @Published private(set) var ready = false
    @Published private(set) var needsBrowser = false
    @Published private(set) var externalBrowser = false

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        host ?? NSApp.keyWindow ?? ASPresentationAnchor()
    }

    func present(_ url: URL, copyOnly: Bool, board: NSPasteboard = .general) -> Bool {
        finish()
        self.url = url
        ready = true
        if copyOnly { copyLink(to: board) } else { openPrivateWindow() }
        // Keep the official flow alive for manual link use if the system
        // browser declines to present a private authentication window.
        return true
    }

    func openPrivateWindow() {
        guard let url, browser == nil else { return }

        // Codex's OAuth URL uses a loopback redirect owned by its app-server.
        // ASWebAuthenticationSession can consume that redirect before it reaches
        // the listener on 127.0.0.1:1455. Use the user's browser for this flow so
        // the official callback is delivered to Codex unchanged.
        if hasLoopbackCallback(url) {
            externalBrowser = NSWorkspace.shared.open(url)
            needsBrowser = !externalBrowser
            return
        }

        let current = UUID()
        generation = current
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                self.browser = nil
                self.needsBrowser = true
                self.externalBrowser = false
            }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = true
        browser = session
        needsBrowser = !session.start()
        if needsBrowser { browser = nil }
    }

    private func hasLoopbackCallback(_ url: URL) -> Bool {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let raw = items.first(where: { $0.name == "redirect_uri" })?.value,
              let callback = URL(string: raw), callback.scheme == "http",
              callback.host == "127.0.0.1" || callback.host == "localhost"
        else { return false }
        return callback.port == nil || callback.port == 1455
    }

    func copyLink(to board: NSPasteboard = .general) {
        guard let url else { return }
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        board.clearContents()
        copied = board.writeObjects([item])
        if copied { paste = (board, board.changeCount) }
    }

    func finish() {
        generation = UUID()
        browser?.cancel()
        browser = nil
        url = nil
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
                Text(presenter.needsBrowser ? "请用授权链接继续" : presenter.externalBrowser ? "已打开浏览器，等待授权" : "等待网页授权")
                    .font(.heading(16))
                Spacer()
                Pill("取消", action: cancel)
            }
            if presenter.ready {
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

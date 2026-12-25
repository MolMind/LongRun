// This test process never opens the user's Keychain, Codex or workspace.
// The only phone it can approve is the ephemeral simulator in its own tenant.
import AppKit
import Foundation
import LongRunCodex
import LongRunCore
import Vision

@main
struct ServerProbe {
    enum Problem: Error { case qr, timeout, unconfirmed }

    @MainActor static func main() async throws {
        let work = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        guard let server = RelayConfiguration.fromEnvironment() else { throw CodexIssue.relay("请配置测试服务器环境变量") }
        let tenant = "probe-" + UUID().uuidString
        let config = try RelayConfiguration(
            relay: server.relay, api: server.api, tenantID: tenant, bootstrapToken: server.bootstrapToken)
        let identity = HostRelayIdentity()
        let service = MacPairingService(configuration: config, identity: identity)
        defer { service.stop() }
        try service.restoreGrants(from: work.appending(path: "grants.json"))
        let phoneFile = work.appending(path: "phone")
        var failed = false
        var approved = false
        var rejected = false
        var snapshots = 0
        service.observePairing = { [weak service] request in
            guard let service else { return }
            Task {
                do {
                    let expected = try String(contentsOf: phoneFile, encoding: .utf8)
                    guard request.phoneDeviceId == expected else {
                        try await service.reject(request)
                        return
                    }
                    if request.requestedScopes == ["session.read", "account.catalog"] && !rejected {
                        try await service.reject(request)
                        rejected = true
                        let next = try await service.createInvitation()
                        try writeQR(service.code(for: next), file: "invite", work: work)
                        return
                    }
                    guard rejected, request.requestedScopes == ["session.read"] else {
                        try await service.reject(request)
                        return
                    }
                    try await service.approve(request, scopes: request.requestedScopes)
                    approved = true
                } catch { failed = true }
            }
        }
        let projection = RelayProjectionCache()
        var book = Book()
        let pool = try book.create(name: "仅供测试的资源池")
        let target = Target(environment: .daily, host: "test", account: "mock", workspace: "fixture", thread: "fixture")
        var watch = WatchState()
        try watch.bind(target, to: pool.id, at: Date())
        book.accounts = [Profile(owner: "fixture", account: target.account, name: "不应同步", poolID: pool.id)]
        service.provideSync = { _ in
            snapshots += 1
            return projection.snapshot(
                hostID: identity.deviceId, book: book, watch: watch, titles: [target.id: "连通性验证"])
        }
        try await service.start()
        let invitation = try await service.createInvitation()
        try writeQR(service.code(for: invitation), file: "first", work: work)
        print("PASS registered, authenticated and decoded the Mac QR image")
        while Date() < invitation.expiresAt && !failed {
            if approved && !service.hasGrants {
                guard snapshots >= 2 else { throw Problem.unconfirmed }
                print(
                    "PASS rejected first request, approved isolated test identity, signed \(snapshots) snapshots, removed revoked grant"
                )
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw failed ? Problem.unconfirmed : Problem.timeout
    }

    @MainActor private static func writeQR(_ code: String, file: String, work: URL) throws {
        guard let image = PairingQRCode.image(for: code),
            let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { throw Problem.qr }
        let scan = VNDetectBarcodesRequest()
        scan.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: cg).perform([scan])
        guard let decoded = scan.results?.first?.payloadStringValue, decoded == code else { throw Problem.qr }
        try PrivateFiles.write(Data(decoded.utf8), to: work.appending(path: file))
    }
}

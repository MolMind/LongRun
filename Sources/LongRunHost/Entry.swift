import AppKit
import Darwin
import Foundation
import LongRunCodex

@main enum Host {
    @MainActor static func main() async {
        // LongRunHost owns the Codex process after launch. Make the helper its
        // own process session before opening Codex so quitting the menu-bar
        // controller cannot terminate the managed client with its parent
        // process group. The host still exits when the Codex window itself
        // closes, because Desktop.run/hostMain keep that lifecycle explicit.
        if getpgrp() != getpid() { _ = setsid() }
        let args = CommandLine.arguments
        let probe = args.count == 2 && args[1] == "--probe"
        do {
            if args.count == 2 && args[1] == "--relay" {
                try await runRelayHost()
                return
            }
            if args.count >= 2, args[1] == "--main-window" {
                var accountID: UUID?
                if args.count == 4, args[2] == "--account" { accountID = UUID(uuidString: args[3]) }
                guard args.count == 2 || accountID != nil else { exit(2) }
                try await Desktop.hostMain(accountID: accountID)
                return
            }
            if probe {
                let root = URL.temporaryDirectory.appending(path: "LongRunTest-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: root) }
                let env = try ProfileHome(id: UUID(), testingIn: root)
                try await Desktop.run(profile: env, request: nil)
                print("PASS independent desktop, WebSocket relay, private backend, process cleanup")
            } else {
                guard args.count == 3, args[1] == "--profile", let id = UUID(uuidString: args[2]) else { exit(2) }
                let env = try ProfileHome(id: id)
                try await Desktop.run(profile: env, request: WindowRequest.consume(env))
            }
        } catch {
            if probe { print("FAIL", (error as? CodexIssue)?.message ?? "无法完成隔离检查。") }
            if args.count == 2, args[1] == "--relay" {
                fputs("LongRun Relay host failed: \((error as? CodexIssue)?.message ?? error.localizedDescription)\n", stderr)
            }
            switch error {
            case CodexIssue.identity: exit(3)
            case CodexIssue.quota: exit(4)
            case CodexIssue.model: exit(5)
            case CodexIssue.login: exit(6)
            default: exit(1)
            }
        }
    }

    @MainActor private static func runRelayHost() async throws {
        guard let relayText = ProcessInfo.processInfo.environment["LONGRUN_RELAY_URL"],
            let relay = URL(string: relayText),
            let tenant = ProcessInfo.processInfo.environment["LONGRUN_RELAY_TENANT"],
            let token = ProcessInfo.processInfo.environment["LONGRUN_RELAY_TOKEN"]
        else { throw CodexIssue.ownership }
        let api: URL
        if let text = ProcessInfo.processInfo.environment["LONGRUN_RELAY_API_URL"], let value = URL(string: text) {
            api = value
        } else {
            guard var components = URLComponents(url: relay, resolvingAgainstBaseURL: false) else {
                throw CodexIssue.ownership
            }
            components.scheme = relay.scheme == "wss" ? "https" : "http"
            let path = components.path
            components.path = path.hasSuffix("/v1/ws") ? String(path.dropLast("/v1/ws".count)) : ""
            api = components.url!
        }
        let configuration = try RelayConfiguration(relay: relay, api: api, tenantID: tenant, bootstrapToken: token)
        let identity = try HostRelayIdentity.load()
        let service = MacPairingService(configuration: configuration, identity: identity)
        print("LongRun Relay host \(identity.deviceId) connecting to \(relay.absoluteString)")
        service.observePairing = { request in
            print(
                "Pairing request \(request.inviteId) from \(request.displayName) scopes=\(request.requestedScopes.joined(separator: ","))"
            )
            if ProcessInfo.processInfo.environment["LONGRUN_RELAY_AUTO_APPROVE"] == "1" {
                Task { try? await service.approve(request, scopes: request.requestedScopes) }
            }
        }
        service.observeFrame = { data in
            if let value = String(data: data, encoding: .utf8) { print("Relay frame \(value.prefix(200))") }
        }
        try await service.start()
        if ProcessInfo.processInfo.environment["LONGRUN_RELAY_CREATE_INVITE"] == "1" {
            let scopes =
                ProcessInfo.processInfo.environment["LONGRUN_RELAY_INVITE_SCOPES"]?.split(separator: ",").map(
                    String.init)
                ?? ["session.read", "account.catalog", "pool.read"]
            let invitation = try await service.createInvitation(scopes: scopes)
            print("LongRun pairing code: \(try service.code(for: invitation))")
        }
        print("LongRun Relay host online. Press Ctrl-C to stop.")
        while !Task.isCancelled { try await Task.sleep(for: .seconds(86_400)) }
    }
}

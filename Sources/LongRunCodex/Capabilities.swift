import Foundation
import LongRunCore

/// One probe per signed installation revision and transport. A failed Unix
/// probe does not disable native launch, sign-in, or quota reads over stdio.
@MainActor enum CodexCapabilities {
    enum Feature: String { case account, control }
    private static var verified = Set<String>()
    private static var pending = [String: Task<Void, Error>]()

    static func require(_ feature: Feature, installation: Installation) async throws {
        let key = installation.revision + feature.rawValue
        if verified.contains(key) { return }
        if let task = pending[key] { return try await task.value }
        let task = Task<Void, Error> {
            do {
                try await probe(feature, installation: installation)
                guard try await Installation.checked().revision == installation.revision else { throw CodexIssue.unsupported }
            } catch let error as CodexIssue where error == .unsupported || error == .missing {
                throw error
            } catch {
                throw feature == .account ? CodexIssue.accountProtocol : CodexIssue.guardProtocol
            }
        }
        pending[key] = task
        defer { pending[key] = nil }
        try await task.value
        verified.insert(key)
        try Task.checkCancellation()
    }

    private static func probe(_ feature: Feature, installation: Installation) async throws {
        let root = URL.temporaryDirectory.appending(path: "LongRunCheck-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = try ProfileHome(id: UUID(), testingIn: root)
        let server = try Backend(profile, installation: installation, standby: feature == .account)
        do {
            try await server.ready()
            let client = try feature == .account ? CodexConnection(standby: server)
                : CodexConnection(profile, endpoint: server.endpoint)
            defer { client.close() }
            try await client.connect()
            guard try await client.isSignedOut() else { throw CodexIssue.isolated }
            if feature == .control {
                guard let loaded = try await client.list("thread/loaded/list") as? [String], loaded.isEmpty,
                      try await client.list("thread/list").isEmpty else { throw CodexIssue.isolated }
                try await verifyRequests(installation, profile: profile)
            }
        } catch {
            await server.stop()
            throw error
        }
        await server.stop()
    }

    // Probe the write surface without creating a thread or submitting a turn.
    static func supportsControl(_ data: Data) throws -> Bool {
        guard let schema = try JSONSerialization.jsonObject(with: data) as? JSON,
              let requests = schema["oneOf"] as? [JSON] else { return false }
        let methods = Set(requests.flatMap { request -> [String] in
            let properties = request["properties"] as? JSON
            return (properties?["method"] as? JSON)?["enum"] as? [String] ?? []
        })
        return Set(["thread/list", "thread/read", "thread/loaded/list", "thread/turns/list", "thread/queue/list",
                    "thread/resume", "turn/interrupt", "turn/start", "account/read"]).isSubset(of: methods)
    }

    private static func verifyRequests(_ installation: Installation, profile: ProfileHome) async throws {
        let folder = try PrivateFiles.directory(profile.temp.appending(path: "Protocol"))
        let tool = Process()
        tool.executableURL = installation.cli
        tool.arguments = ["app-server", "generate-json-schema", "--experimental", "--out", folder.path]
        tool.environment = profile.environment
        tool.currentDirectoryURL = profile.work
        tool.standardInput = FileHandle.nullDevice
        tool.standardOutput = FileHandle.nullDevice
        tool.standardError = FileHandle.nullDevice
        try tool.run()
        defer { if tool.isRunning { tool.terminate() } }
        for _ in 0..<200 where tool.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        guard !tool.isRunning, tool.terminationStatus == 0,
              try supportsControl(Data(contentsOf: folder.appending(path: "ClientRequest.json")))
        else { throw CodexIssue.guardProtocol }
    }
}

extension Accounts {
    package func prepareControl() async throws {
        try await CodexCapabilities.require(.control, installation: install())
    }
}

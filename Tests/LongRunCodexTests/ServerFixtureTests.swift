import Foundation
import LongRunCore
import Testing
@testable import LongRunCodex

@MainActor final class FakeProvider {
    let http: Loopback
    private(set) var posts = 0
    private(set) var toolResults: [JSON] = []
    var items: [JSON] = []
    var failFirst = true
    // Hold a specific local response until both test readers have observed the same turn.
    var hold: Int?

    init() throws { http = try Loopback() }

    func start() async throws -> UInt16 {
        try await http.listen { [weak self] wire, _ in
            guard let self else { return }
            let (lines, body) = try await wire.header()
            let fields = try Wire.fields(lines)
            guard lines.first == "POST /v1/responses HTTP/1.1", let size = Int(fields["content-length"] ?? ""),
                size >= body.count, size <= 4 * 1024 * 1024
            else {
                try await wire.write(
                    Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                return
            }
            var bytesIn = body
            while bytesIn.count < size { bytesIn += try await wire.read(max: size - bytesIn.count) }
            if !self.failFirst {
                let request = try JSONSerialization.jsonObject(with: bytesIn) as? JSON
                // Only the last item can be the new tool result. Prior outputs are repeated in history.
                if let last = (request?["input"] as? [JSON])?.last, last["type"] as? String == "function_call_output" {
                    self.toolResults.append(last)
                }
            }
            self.posts += 1
            let index = self.posts
            for _ in 0..<400 where self.hold == index {
                try await Task.sleep(for: .milliseconds(25))
            }
            guard self.hold != index else { throw CodexIssue.timeout }
            let response: Data
            let header: String
            if index == 1 && self.failFirst {
                header = "429 Too Many Requests\r\nContent-Type: application/json"
                let error: JSON = [
                    "type": "usage_limit_reached", "plan_type": "plus", "message": "mock",
                    "resets_at": Int(Date().timeIntervalSince1970) + 7200, "resets_in_seconds": 7200,
                ]
                response = try JSONSerialization.data(withJSONObject: ["error": error])
            } else {
                header = "200 OK\r\nContent-Type: text/event-stream"
                let item: JSON =
                    self.items.isEmpty
                    ? [
                        "type": "message", "role": "assistant", "id": "msg_test_\(index)",
                        "content": [["type": "output_text", "text": "OK"]],
                    ]
                    : self.items.removeFirst()
                let responseID = "resp_test_\(index)"
                let final: JSON = ["id": responseID, "status": "completed", "output": [JSON]()]
                let data: [JSON] = [
                    ["type": "response.created", "response": ["id": responseID]],
                    ["type": "response.output_item.done", "item": item],
                    ["type": "response.completed", "response": final],
                ]
                var bytes = Data()
                for record in data {
                    guard let type = record["type"] as? String else { continue }
                    bytes += Data("event: \(type)\ndata: ".utf8)
                    bytes += try JSONSerialization.data(withJSONObject: record)
                    bytes += Data("\n\n".utf8)
                }
                response = bytes
            }
            let head = "HTTP/1.1 \(header)\r\nContent-Length: \(response.count)\r\nConnection: close\r\n\r\n"
            try await wire.write(Data(head.utf8) + response)
        }
    }

    /// Only a fresh, signed-out backend and a loopback Responses provider.
    static func withThread(guardIndex: UUID? = nil, stableInstance: Bool = false, onBackend: ((Backend) -> Void)? = nil,
        _ run: @MainActor (FakeProvider, ProfileHome, CodexConnection, CodexConnection, String) async throws -> Void
    ) async throws {
        let service = try FakeProvider()
        let port = try await service.start()
        defer { service.http.stop() }
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let accountHome = try ProfileHome(id: UUID(), testingIn: folder)
        let env = try stableInstance ? ProfileHome(instance: #require(guardIndex), account: accountHome) : accountHome
        let config = """
            cli_auth_credentials_store = "file"
            model_provider = "fixture"
            model = "longrun-local"
            [analytics]
            enabled = false
            [feedback]
            enabled = false
            [model_providers.fixture]
            name = "LongRun Fixture"
            base_url = "http://127.0.0.1:\(port)/v1"
            wire_api = "responses"
            requires_openai_auth = false
            request_max_retries = 0
            stream_max_retries = 0
            """
        try PrivateFiles.write(Data(config.utf8), to: env.home.appending(path: "config.toml"))
        guard env.test, env.store == "file" else { throw CodexIssue.isolated }
        let backend = try await Backend(env, installation: Installation.checked(), guardIndex: guardIndex)
        do {
            try await backend.ready()
            let link = try CodexConnection(env, endpoint: backend.endpoint)
            defer { link.close() }
            try await link.connect()
            guard try await link.isSignedOut() else { throw CodexIssue.ownership }
            let monitor = try CodexConnection(env, endpoint: backend.endpoint)
            defer { monitor.close() }
            try await monitor.connect()
            let response = try await link.request(
                "thread/start",
                [
                    "cwd": env.work.path, "sandbox": "read-only", "approvalPolicy": "on-request",
                    "threadSource": "fixture", "modelProvider": "fixture", "model": "longrun-local",
                ])
            guard response["modelProvider"] as? String == "fixture" else { throw CodexIssue.ownership }
            let thread = try #require(response["thread"] as? JSON)
            let id = try #require(thread["id"] as? String)
            #expect(!ThreadDecoder.belongsToApp(thread, since: .distantPast))
            onBackend?(backend)
            try await run(service, env, link, monitor, id)
        } catch {
            await backend.stop()
            throw error
        }
        await backend.stop()
    }
}

@MainActor struct ServerFixtureTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LONGRUN_TEST_CODEX"] == "1"))
    func officialProviderLimitAndCorrelatedReadback() async throws {
        try await FakeProvider.withThread { service, env, link, monitor, id in
            var forwarded: [CodexConnection.Evidence] = []
            monitor.observeEvidence = { forwarded.append($0) }
            var events: [CodexConnection.Evidence] = []
            link.observeEvidence = { events.append($0) }
            var tags: [UUID] = []
            var turns: [String] = []
            for index in 0..<2 {
                let turn: String
                if index == 0 {
                    let token = UUID()
                    tags.append(token)
                    let response = try await link.request(
                        "turn/start",
                        [
                            "threadId": id, "clientUserMessageId": token.uuidString,
                            "input": [
                                ["type": "text", "text": "local verification", "text_elements": [String]()] as JSON
                            ],
                        ])
                    turn = try #require((response["turn"] as? JSON)?["id"] as? String)
                } else {
                    let target = Target(
                        environment: .isolated(env.id), host: link.endpoint.instance.uuidString,
                        account: "fixture", workspace: "temporary", thread: id)
                    let journal = try WatchJournal(url: env.folder.appending(path: "guard-test.json"))
                    try journal.update { $0.grant(target, at: Date(), automatic: true) }
                    let loop = GuardLoop(journal: journal)
                    let fixture = FixtureGuardHost(owner: link, monitor: monitor, target: target)
                    try await loop.check(target, with: fixture) { fixture.now }
                    #expect(service.posts == 1)
                    fixture.now += 7200
                    try await loop.check(target, with: fixture) { fixture.now }
                    #expect(service.posts == 1)
                    fixture.now += 86400
                    try await loop.check(target, with: fixture) { fixture.now }
                    try await loop.check(target, with: fixture) { fixture.now }
                    #expect(service.posts == 2)
                    #expect(journal.state.review.last?.confirmed == 1)
                    #expect(journal.state.review.last?.intents == 1)
                    #expect(journal.state.records[target.id]?.failure == nil)
                    tags.append(try #require(fixture.sent))
                    turn = try #require(fixture.submittedTurn)
                }
                turns.append(turn)
                let expected = CodexConnection.Evidence.terminal(
                    thread: id, turn: turn, status: index == 0 ? "failed" : "completed", limit: index == 0)
                for _ in 0..<150 {
                    if events.contains(expected)
                        || events.contains(where: {
                            if case .terminal(let t, let v, _, _) = $0 { return t == id && v == turn }
                            return false
                        })
                    {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard events.contains(expected) else {
                    let summary = events.map { event in
                        switch event {
                        case .limit(_, _, let retry): return "limit retry=\(retry)"
                        case .terminal(_, _, let status, let limit): return "\(status) limit=\(limit)"
                        }
                    }
                    Issue.record(
                        "Local turn \(index) missing expected terminal status after \(service.posts) fixture posts. Events \(summary)"
                    )
                    throw CodexIssue.timeout
                }
                let loaded = try await monitor.request("thread/loaded/list", ["limit": 100])
                #expect((loaded["data"] as? [String])?.contains(id) == true)
                let summary = try await monitor.request(
                    "thread/turns/list", ["threadId": id, "limit": 1, "itemsView": "notLoaded"])
                let current = try #require((summary["data"] as? [JSON])?.first)
                let listing = try await monitor.request(
                    "thread/list",
                    [
                        "includedThreadIds": [id], "useStateDbOnly": true,
                        "sourceKinds": ["appServer", "vscode"], "limit": 100,
                    ])
                let info = try await monitor.request("thread/read", ["threadId": id, "includeTurns": false])
                let byRead = try #require(info["thread"] as? JSON)
                let listStatus = ((listing["data"] as? [JSON])?.first?["status"] as? JSON)?["type"] as? String
                let status = try #require(byRead["status"] as? JSON)
                let detected = ThreadDecoder.activity(status, turn: current)
                #expect(listStatus == status["type"] as? String)
                #expect(detected == (index == 0 ? .exhausted(willRetry: false, terminal: true) : .ended))
                #expect(current["items"] as? [String] == [])
                #expect(forwarded.isEmpty)
                #expect(current["id"] as? String == turn)
                if index == 0 {
                    #expect(events.contains(.limit(thread: id, turn: turn, retrying: false)))
                }
            }
            let history = try await link.request(
                "thread/turns/list", ["threadId": id, "limit": 2, "itemsView": "full"])
            let data = try #require(history["data"] as? [JSON])
            #expect(data.count == 2)
            #expect(service.posts == 2)
            #expect(turns[0] != turns[1])
            for i in turns.indices {
                let turn = try #require(data.first { $0["id"] as? String == turns[i] })
                let receipt = ThreadDecoder.receipt(turn, matching: tags[i])
                #expect(receipt == tags[i])
            }
        }
    }
}

/// This test harness has exactly one fixture writer and no editor. The live
/// desktop does not give us that guarantee, so this adapter is test-only.
@MainActor private final class FixtureGuardHost: GuardProvider {
    let owner: CodexConnection
    let monitor: CodexConnection
    let target: Target
    let began = Date()
    var now: Date
    var sent: UUID?
    var submittedTurn: String?

    init(owner: CodexConnection, monitor: CodexConnection, target: Target) {
        self.owner = owner
        self.monitor = monitor
        self.target = target
        now = began + 5
    }

    func current(_ target: Target) async throws -> Observation {
        guard self.target == target, monitor.profile.test, owner.profile.test else { throw CodexIssue.ownership }
        let info = try await monitor.request("thread/read", ["threadId": target.thread, "includeTurns": false])
        let history = try await monitor.request(
            "thread/turns/list", ["threadId": target.thread, "limit": 1, "itemsView": "full"])
        guard let thread = info["thread"] as? JSON, thread["modelProvider"] as? String == "fixture",
            let status = thread["status"] as? JSON, let turn = (history["data"] as? [JSON])?.first,
            let id = turn["id"] as? String
        else { throw CodexIssue.ownership }
        let receipt = sent.flatMap { ThreadDecoder.receipt(turn, matching: $0) }
        return Observation(
            target: target, turn: id, activity: ThreadDecoder.activity(status, turn: turn),
            time: receipt == nil ? began : now, input: .clear, settings: "local-fixture",
            revision: "exclusive-test-writer", receipt: receipt)
    }

    func quota(_ target: Target) async throws -> Reading {
        let age = now.timeIntervalSince(began)
        return Reading(
            account: target.account, checked: now,
            windows: [
                .init(
                    id: "short", minutes: 300, remaining: age < 7200 ? 0 : 90,
                    reset: age < 7200 ? began + 7200 : now + 7200),
                .init(
                    id: "week", minutes: 10080, remaining: age < 93600 ? 0 : 90,
                    reset: age < 93600 ? began + 93600 : now + 86400),
            ], allowed: age >= 93600)
    }

    func startIfUnchanged(_ action: Continuation) async throws {
        let latest = try await current(action.target)
        guard owner.profile.test, latest.turn == action.failedTurn, latest.revision == action.revision, sent == nil,
            latest.settings == action.settings, latest.activity == .exhausted(willRetry: false, terminal: true)
        else { throw CodexIssue.ownership }
        sent = action.id
        let response = try await owner.request(
            "turn/start",
            [
                "threadId": action.target.thread, "clientUserMessageId": action.id.uuidString,
                "input": [["type": "text", "text": action.text, "text_elements": [String]()] as JSON],
            ])
        submittedTurn = (response["turn"] as? JSON)?["id"] as? String
        for _ in 0..<80 {
            let value = try await current(action.target)
            if value.receipt == sent && value.activity == .ended { return }
            try await Task.sleep(for: .milliseconds(80))
        }
        throw CodexIssue.timeout
    }
}

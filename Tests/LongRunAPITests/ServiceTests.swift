import Foundation
import Testing
import LongRunCore
@testable import LongRunAPI

@MainActor struct ServiceTests {
    private let fixture = TestCapacity()
    private let api: LocalAPI
    init() {
        let api = LocalAPI()
        self.api = api
        fixture.attach(api.pool)
    }

    private func response(_ body: Object, token: String? = nil, origin: String? = nil) async throws -> (
        HTTPURLResponse, Data
    ) {
        let address = try #require(api.address)
        let url = try #require(URL(string: address + "/responses"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + (token ?? api.secret ?? ""), forHTTPHeaderField: "Authorization")
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (bytes, reply) = try await session.data(for: request)
        let http = try #require(reply as? HTTPURLResponse)
        return (http, bytes)
    }

    @Test func p7LifecycleKeysStreamingToolsAndExhaustion() async throws {
        let a = MockSource(name: "A", capacity: 2)
        let b = MockSource(name: "B", capacity: 1)
        fixture.sources.append(a)
        fixture.sources.append(b)
        try await api.start()
        defer { api.stop() }
        let url = try #require(api.address)
        #expect(url.hasPrefix("http://127.0.0.1:"))
        let old = try #require(api.secret)
        let base: Object = ["model": "longrun-mock", "input": "test"]
        try api.rotate()
        let blocked = try await response(base, token: old)
        #expect(blocked.0.statusCode == 401)
        let crossOrigin = try await response(base, origin: "https://example.invalid")
        #expect(crossOrigin.0.statusCode == 400)
        #expect(fixture.sources[0].remaining == 2)
        var function = base
        function["tools"] = [["type": "function", "name": "fixture"]]
        function["stream"] = true
        let stream = try await response(function)
        #expect(stream.0.statusCode == 200)
        #expect(stream.0.value(forHTTPHeaderField: "Content-Type") == "text/event-stream")
        let events = try String(decoding: stream.1, as: UTF8.self).components(separatedBy: "\n")
            .filter { $0.hasPrefix("data: ") }
            .compactMap { try JSONSerialization.jsonObject(with: Data($0.dropFirst(6).utf8)) as? Object }
        #expect(events.first?["type"] as? String == "response.created")
        #expect(events.last?["type"] as? String == "response.completed")
        #expect(events.compactMap { $0["sequence_number"] as? Int } == Array(events.indices))
        #expect(events.contains { $0["type"] as? String == "response.function_call_arguments.done" })
        let final = try #require(events.last?["response"] as? Object)
        let item = try #require((final["output"] as? [Object])?.first)
        let call = try #require(item["call_id"] as? String)
        let id = try #require(final["id"] as? String)
        let output: Object = [
            "model": "longrun-mock", "previous_response_id": id,
            "input": [["type": "function_call_output", "call_id": call, "output": "ok"]],
        ]
        let tool = try await response(output)
        #expect(tool.0.statusCode == 200)
        #expect(String(decoding: tool.1, as: UTF8.self).contains("模拟工具结果"))
        let repeated = try await response(output)
        #expect(repeated.0.statusCode == 409)
        #expect(String(decoding: repeated.1, as: UTF8.self).contains("tool_result_already_accepted"))
        #expect(fixture.sources.map(\.remaining) == [0, 1])
        let pinned = try await response(base.merging(["previous_response_id": id]) { _, v in v })
        #expect(pinned.0.statusCode == 429)
        #expect(fixture.sources.map(\.remaining) == [0, 1])
        let other = try await response(base.merging(["stream": true]) { _, v in v })
        #expect(String(decoding: other.1, as: UTF8.self).contains("response.output_text.delta"))
        let exhausted = try await response(base)
        #expect(exhausted.0.statusCode == 429)
        #expect(exhausted.0.value(forHTTPHeaderField: "Retry-After") != nil)
        #expect(String(decoding: exhausted.1, as: UTF8.self).contains("retry_at"))
        api.stop()
        #expect(api.address == nil && api.secret == nil)
    }

    @Test func p7RetryOnlyBeforeExecution() throws {
        let pool = FixturePool()
        fixture.attach(pool)
        let a = MockSource(name: "A")
        let b = MockSource(name: "B")
        let data = Data(#"{"model":"longrun-mock","input":"test"}"#.utf8)
        for scenario in [Attempt.deniedBeforeExecution, .possiblyExecuted, .outputStarted] {
            fixture.sources = [a, b]
            var calls = [UUID]()
            pool.simulate = { source in
                calls.append(source)
                return source == a.id ? scenario : .accepted
            }
            let result = try? pool.handle(data, now: Date())
            if scenario == .deniedBeforeExecution {
                #expect(result != nil)
                #expect(calls == [a.id, b.id])
            } else {
                #expect(result == nil)
                #expect(calls == [a.id])
            }
        }
    }

    @Test func rejectBadFramesAndUnsupportedSources() async throws {
        await #expect(throws: TransportError.self) { try await api.start() }
        #expect(throws: TransportError.self) { try Wire.fields(["POST", "authorization: a", "Authorization: b"]) }
        #expect(throws: TransportError.self) { try Wire.fields(["POST", "host : invalid"]) }
        fixture.sources.append(MockSource(name: "A"))
        try await api.start()
        defer { api.stop() }
        for request: Object in [
            ["model": "real", "input": "test"], ["model": "longrun-mock"],
            ["model": "longrun-mock", "input": "test", "stream": 1],
            ["model": "longrun-mock", "input": "test", "tools": [["type": "shell"]]],
            ["model": "longrun-mock", "input": "test", "tools": "malformed"],
            ["model": "longrun-mock", "input": "test", "background": true],
        ] {
            let reply = try await response(request)
            #expect(reply.0.statusCode == 400)
        }
        #expect(fixture.sources[0].remaining == 10)
    }
}

extension ServiceTests {
    @Test func namedContextStaysOnOriginalSourceAndExpiresSafely() throws {
        let pool = FixturePool()
        fixture.attach(pool)
        let start = Date()
        let a = MockSource(name: "A", capacity: 1, reset: start + 7200)
        let b = MockSource(name: "B")
        fixture.sources = [a, b]
        let request = Data(#"{"model":"longrun-mock","input":"fixture","conversation":"fixture-conversation"}"#.utf8)
        let result = try pool.handle(request, now: start)
        let id = try #require(result.object["id"] as? String)
        #expect(pool.contexts[id]?.source == a.id)
        #expect(!pool.conversations.keys.contains("fixture-conversation"))
        do {
            _ = try pool.handle(request, now: start + 3601)
            Issue.record("A pinned conversation switched silently")
        } catch let failure as APIError {
            #expect(failure.status == 429)
            #expect(failure.reset == a.reset)
        }
        #expect(pool.contexts[id] == nil)
        let followUp = try JSONSerialization.data(withJSONObject: [
            "model": "longrun-mock", "input": "fixture", "previous_response_id": id,
        ])
        do {
            _ = try pool.handle(followUp, now: start + 3602)
            Issue.record("Expired context was accepted")
        } catch let failure as APIError { #expect(failure.status == 404) }
        _ = try pool.handle(request, now: start + 7201)
        #expect(fixture.sources.map(\.remaining) == [0, 10])
        fixture.sources.removeFirst()
        do {
            _ = try pool.handle(request, now: start + 7202)
            Issue.record("A removed source was silently replaced")
        } catch let failure as APIError { #expect(failure.status == 409) }
        #expect(fixture.sources[0].remaining == 10)
        pool.clear()
        #expect(pool.contexts.isEmpty && pool.conversations.isEmpty)
    }

    @Test func p7RealListenerModelListAndConcurrentAccounting() async throws {
        fixture.sources.append(MockSource(name: "A", capacity: 3))
        fixture.sources.append(MockSource(name: "B", capacity: 2))
        try await api.start()
        defer { api.stop() }
        let address = try #require(api.address)
        let url = try #require(URL(string: address + "/models"))
        let port = try #require(url.port)
        let inspection = Process()
        let output = Pipe()
        inspection.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        inspection.arguments = ["-nP", "-a", "-p", String(getpid()), "-iTCP:\(port)", "-sTCP:LISTEN", "-Fn"]
        inspection.standardOutput = output
        inspection.standardError = FileHandle.nullDevice
        try inspection.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        inspection.waitUntilExit()
        let endpoints = String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("n") }
        #expect(endpoints.map(String.init) == ["n127.0.0.1:\(port)"])

        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 4
        let client = URLSession(configuration: config)
        defer { client.invalidateAndCancel() }
        var request = URLRequest(url: url)
        let (_, denied) = try await client.data(for: request)
        #expect((denied as? HTTPURLResponse)?.statusCode == 401)
        let key = try #require(api.secret)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let (models, ok) = try await client.data(for: request)
        #expect((ok as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: models, as: UTF8.self).contains("longrun-mock"))
        request.url = URL(string: address + "/responses")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"model":"longrun-mock","input":"ping"}"#.utf8)
        let post = request
        let results = try await withThrowingTaskGroup(of: Int.self, returning: [Int].self) { group in
            for _ in 0..<12 {
                group.addTask {
                    let (_, reply) = try await client.data(for: post)
                    return (reply as? HTTPURLResponse)?.statusCode ?? 0
                }
            }
            var values = [Int]()
            for try await status in group { values.append(status) }
            return values
        }
        #expect(results.filter { $0 == 200 }.count == 5)
        #expect(results.filter { $0 == 429 }.count == 7)
        #expect(fixture.sources.map(\.remaining) == [0, 0])
        let ids = fixture.sources.map(\.id)
        for id in ids { fixture.sources.removeAll { $0.id == id } }
        api.stop()
        #expect(api.address == nil && api.secret == nil)
    }
}

extension ServiceTests {
    @Test func p7RestartForgetsContextAndInvalidatesFirstSessionKey() async throws {
        fixture.sources.append(MockSource(name: "A"))
        try await api.start()
        defer { api.stop() }
        let previousKey = try #require(api.secret)
        let base: Object = ["model": "longrun-mock", "input": "fixture"]
        let first = try await response(base)
        let payload = try #require(JSONSerialization.jsonObject(with: first.1) as? Object)
        let id = try #require(payload["id"] as? String)
        api.stop()
        api.stop()
        #expect(api.address == nil && api.secret == nil)
        #expect(api.pool.contexts.isEmpty)
        try await api.start()
        let denied = try await response(base, token: previousKey)
        #expect(denied.0.statusCode == 401)
        let missing = try await response(base.merging(["previous_response_id": id]) { _, b in b })
        #expect(missing.0.statusCode == 404)
        #expect(fixture.sources[0].remaining == 9)
        let final = try await response(base)
        #expect(final.0.statusCode == 200 && fixture.sources[0].remaining == 8)
    }
}

private struct MockSource {
    let id = UUID()
    let capacity: Int
    var remaining: Int
    var reset: Date
    init(name: String, capacity: Int = 10, reset: Date = Date() + 18000) {
        self.capacity = capacity
        self.remaining = capacity
        self.reset = reset
    }
}

@MainActor private final class TestCapacity {
    var sources: [MockSource] = []
    func attach(_ pool: FixturePool) {
        pool.members = { [self] time in
            for i in sources.indices where sources[i].reset <= time {
                sources[i].remaining = sources[i].capacity
                sources[i].reset = time + 18000
            }
            return sources.map { APIMember(id: $0.id, available: $0.remaining > 0, reset: $0.reset) }
        }
        pool.simulate = { [self] id in
            guard let i = sources.firstIndex(where: { $0.id == id }) else { return .deniedBeforeExecution }
            sources[i].remaining -= 1
            return .accepted
        }
    }
}

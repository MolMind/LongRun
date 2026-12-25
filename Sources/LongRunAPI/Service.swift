import Foundation
import LongRunCore

@MainActor package final class LocalAPI {
    private var listener: Loopback?
    private var key = ""
    let pool = FixturePool()
    package var changed: (() -> Void)?

    package var address: String? { listener?.port.map { "http://127.0.0.1:\($0)/v1" } }
    package var secret: String? { address == nil ? nil : key }

    package init(members: @escaping (Date) -> [APIMember] = { _ in [] }) {
        pool.members = members
    }

    package func start() async throws {
        guard listener == nil, !pool.members(Date()).isEmpty else { throw TransportError.unavailable }
        let server = try Loopback()
        key = try randomToken()
        listener = server
        do {
            _ = try await server.listen { [weak self] client, port in
                try await self?.serve(client, port: port)
            }
            changed?()
        } catch {
            stop()
            throw error
        }
    }
    package func rotate() throws {
        guard address != nil else { throw TransportError.unavailable }
        key = try randomToken()
    }
    package func stop() {
        listener?.stop()
        listener = nil
        key = ""
        pool.clear()
        changed?()
    }

    private func validate(_ value: String?) throws {
        guard !key.isEmpty, let value, value == "Bearer " + key else { throw APIError(401, "unauthorized") }
    }

    private func serve(_ client: Wire, port: UInt16) async throws {
        let deadline = Task {
            try await Task.sleep(for: .seconds(12))
            client.close()
        }
        defer { deadline.cancel() }
        let result: Reply
        do {
            let request = try await client.header()
            let fields = try Wire.fields(request.lines)
            guard fields["host"] == "127.0.0.1:\(port)", fields["origin"] == nil, fields["transfer-encoding"] == nil,
                fields["content-encoding"] == nil, fields["expect"] == nil
            else { throw APIError(400, "invalid_headers") }
            try validate(fields["authorization"])
            if request.lines.first == "GET /v1/models HTTP/1.1" {
                let models: Object = [
                    "object": "list", "data": [["id": "longrun-mock", "object": "model", "owned_by": "local"]],
                ]
                try await json(client, status: 200, object: models)
                return
            }
            guard request.lines.first == "POST /v1/responses HTTP/1.1" else { throw APIError(404, "unknown_route") }
            guard fields["content-type"]?.lowercased().split(separator: ";").first == "application/json",
                let raw = fields["content-length"], raw.utf8.allSatisfy({ (48...57).contains($0) }),
                let length = Int(raw), length > 0
            else { throw APIError(400, "invalid_request") }
            guard length <= 1024 * 1024, request.body.count <= length else { throw APIError(413, "body_too_large") }
            var body = request.body
            while body.count < length { body += try await client.read(max: length - body.count) }
            try validate(fields["authorization"])
            try Task.checkCancellation()
            result = try pool.handle(body, now: Date())
            changed?()
        } catch {
            let issue = error as? APIError ?? APIError(400, "invalid_request")
            var info: Object = ["type": "local_mock_error", "code": issue.code, "message": issue.code]
            var extra = ""
            if let reset = issue.reset {
                info["retry_at"] = Int(reset.timeIntervalSince1970.rounded(.up))
                extra = "Retry-After: \(max(1, Int(reset.timeIntervalSinceNow.rounded(.up))))\r\n"
            }
            try await json(client, status: issue.status, object: ["error": info], extra: extra)
            return
        }
        if result.stream {
            try await client.write(
                Data(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                        .utf8))
            for event in result.events {
                guard let type = event["type"] as? String else { break }
                var bytes = Data("event: \(type)\ndata: ".utf8)
                bytes += try JSONSerialization.data(withJSONObject: event)
                bytes += Data("\n\n".utf8)
                try await client.write(bytes)
                try await Task.sleep(for: .milliseconds(12))
            }
        } else {
            try await json(client, status: 200, object: result.object)
        }
    }

    private func json(_ client: Wire, status: Int, object: Object, extra: String = "") async throws {
        let body = try JSONSerialization.data(withJSONObject: object)
        let reason = HTTPURLResponse.localizedString(forStatusCode: status)
        let head =
            "HTTP/1.1 \(status) \(reason.unicodeScalars.allSatisfy(\.isASCII) ? reason : "Response")\r\n"
            + "Content-Type: application/json\r\nCache-Control: no-store\r\nConnection: close\r\n"
            + extra + "Content-Length: \(body.count)\r\n\r\n"
        try await client.write(Data(head.utf8) + body)
    }
}

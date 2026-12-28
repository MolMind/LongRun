import Foundation
import LongRunCore

/// The desktop version tested only supports TCP WebSocket URLs. Keep the backend
/// Unix-only and guard the upgrade with a single-use-environment capability.
@MainActor package final class Relay {
    let listener: Loopback
    private let route: String
    private let endpoint: Endpoint
    package private(set) var connected = false
    private let workspace: GuardWorkspace?
    init(endpoint: Endpoint, workspace: GuardWorkspace? = nil) throws {
        self.workspace = workspace
        self.endpoint = endpoint
        self.route = "/" + (try randomToken())
        self.listener = try Loopback()
    }

    package func start() async throws -> URL {
        let port = try await listener.listen { [weak self] client, port in
            guard let self else { return }
            let deadline = Task {
                try await Task.sleep(for: .seconds(8))
                client.close()
            }
            defer { deadline.cancel() }
            let (lines, body) = try await client.header()
            let fields = try Wire.fields(lines)
            guard lines.first == "GET \(route) HTTP/1.1", fields["host"] == "127.0.0.1:\(port)",
                fields["upgrade"]?.lowercased() == "websocket", fields["origin"] == nil,
                fields["content-length"] == nil, fields["transfer-encoding"] == nil,
                fields["sec-websocket-key"] != nil, body.isEmpty
            else { throw TransportError.invalid }
            let server = try UnixPeer(endpoint: endpoint)
            defer { server.cancel() }
            let request = (["GET / HTTP/1.1"] + lines.dropFirst()).joined(separator: "\r\n") + "\r\n\r\n"
            try await server.write(Data(request.utf8))
            var reply = Data()
            let separator = Data("\r\n\r\n".utf8)
            while reply.range(of: separator) == nil && reply.count < 16384 { reply += try await server.read() }
            guard reply.starts(with: "HTTP/1.1 101 ".utf8), let end = reply.range(of: separator)?.upperBound else { return }
            let archive = workspace.map { ArchiveRelay(workspace: $0, endpoint: endpoint) }
            try await client.write(reply.prefix(end))
            if end < reply.endIndex {
                let bytes = Data(reply[end...])
                let first = await archive?.fromServer(bytes) ?? bytes
                if !first.isEmpty { try await client.write(first) }
            }
            deadline.cancel()
            connected = true
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    do {
                        while !Task.isCancelled {
                            let bytes = try await server.read()
                            let output = await archive?.fromServer(bytes) ?? bytes
                            if !output.isEmpty { try await client.write(output) }
                        }
                    } catch {}
                }
                group.addTask {
                    do {
                        while !Task.isCancelled {
                            let bytes = try await client.read()
                            let output = await archive?.fromDesktop(bytes) ?? bytes
                            if !output.isEmpty { try await server.write(output) }
                        }
                    } catch {}
                }
                _ = await group.next()
                group.cancelAll()
            }
        }
        guard let url = URL(string: "ws://127.0.0.1:\(port)\(route)") else { throw TransportError.invalid }
        return url
    }

    package func stop() { listener.stop() }
}

import Foundation
import Network
import Security

package enum TransportError: Error {
    case unavailable, closed, invalid, timeout
}

package func randomToken() throws -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
        throw TransportError.unavailable
    }
    return Data(bytes).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
}

package struct Wire: Sendable {
    let connection: NWConnection

    init(_ connection: NWConnection) {
        self.connection = connection
        connection.start(queue: .global(qos: .utility))
    }

    package func close() { connection.cancel() }

    package func read(max: Int = 65536) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, _, error in
                    if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else {
                        continuation.resume(throwing: error ?? TransportError.closed as Error)
                    }
                }
            }
        } onCancel: {
            close()
        }
    }

    package func write(_ data: Data) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(
                    content: data,
                    completion: .contentProcessed { error in
                        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                    })
            }
        } onCancel: {
            close()
        }
    }

    package func header() async throws -> (lines: [String], body: Data) {
        var buffer = Data()
        let separator = Data("\r\n\r\n".utf8)
        while buffer.count < 16384 {
            buffer += try await read(max: 16384 - buffer.count)
            if let split = buffer.range(of: separator) {
                let bytes = buffer[..<split.lowerBound]
                guard bytes.allSatisfy({ (32...126).contains($0) || $0 == 13 || $0 == 10 }),
                    let text = String(data: bytes, encoding: .ascii)
                else { throw TransportError.invalid }
                let lines = text.components(separatedBy: "\r\n")
                guard lines.allSatisfy({ !$0.contains("\n") && !$0.contains("\r") }) else {
                    throw TransportError.invalid
                }
                return (lines, Data(buffer[split.upperBound...]))
            }
        }
        throw TransportError.invalid
    }

    package static func fields(_ lines: [String]) throws -> [String: String] {
        var result = [String: String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw TransportError.invalid }
            let key = line[..<colon].lowercased()
            guard !key.isEmpty, key.utf8.allSatisfy({ ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 }),
                result[key] == nil
            else { throw TransportError.invalid }
            result[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return result
    }
}

@MainActor package final class Loopback {
    package typealias Handler = @MainActor (Wire, UInt16) async throws -> Void
    private let listener: NWListener
    private var started: CheckedContinuation<UInt16, Error>?
    private var clients = [UUID: Task<Void, Never>]()
    package private(set) var port: UInt16?

    package init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
    }

    package func listen(_ handle: @escaping Handler) async throws -> UInt16 {
        guard port == nil && started == nil else { throw TransportError.invalid }
        return try await withCheckedThrowingContinuation { continuation in
            started = continuation
            listener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        guard let port = self.listener.port?.rawValue else { self.stop(); return }
                        self.port = port
                        self.started?.resume(returning: port)
                        self.started = nil
                    case .failed, .cancelled: self.stop()
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, let port = self.port, self.clients.count < 24,
                        case .hostPort(.ipv4(.loopback), _) = connection.endpoint
                    else {
                        connection.cancel()
                        return
                    }
                    let id = UUID()
                    let wire = Wire(connection)
                    self.clients[id] = Task { [weak self] in
                        defer { wire.close(); self?.clients[id] = nil }
                        try? await handle(wire, port)
                    }
                }
            }
            listener.start(queue: .main)
        }
    }

    package func stop() {
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
        port = nil
        started?.resume(throwing: TransportError.unavailable)
        started = nil
        clients.values.forEach { $0.cancel() }
        clients.removeAll()
    }

    deinit { listener.cancel() }
}

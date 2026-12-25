import Foundation

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Each pairing has an independent WSS channel and uses the system trust store.
@MainActor
final class RelaySocket {
    private let session: URLSession
    private let socket: URLSessionWebSocketTask

    init(url: URL) throws {
        guard InviteReference.validRelay(url) else { throw ClientError.invalidInvite }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.waitsForConnectivity = false
        session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        socket = session.webSocketTask(with: url)
        socket.maximumMessageSize = Wire.maxBytes
        socket.resume()
    }

    func send(_ data: Data) async throws {
        try Task.checkCancellation()
        guard data.count <= Wire.maxBytes, socket.state == .running else { throw ClientError.disconnected }
        try await socket.send(.data(data))
    }

    func receive(timeout: TimeInterval) async throws -> Data {
        let task = socket
        let expires = Date().addingTimeInterval(timeout)
        let timer = Task {
            try await Task.sleep(for: .seconds(timeout))
            task.cancel(with: .goingAway, reason: nil)
        }
        defer { timer.cancel() }
        do {
            let message = try await withTaskCancellationHandler {
                try await task.receive()
            } onCancel: {
                task.cancel(with: .goingAway, reason: nil)
            }
            try Task.checkCancellation()
            switch message {
            case .string(let value): return Data(value.utf8)
            case .data(let value): return value
            @unknown default: throw ClientError.invalidFrame
            }
        } catch {
            throw Date() >= expires ? ClientError.timedOut : ClientError.disconnected
        }
    }

    func close() {
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    deinit { session.invalidateAndCancel() }
}

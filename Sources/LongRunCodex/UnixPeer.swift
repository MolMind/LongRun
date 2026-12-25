import Darwin
import Dispatch
import Foundation
import LongRunCore

/// Check the peer on the very same descriptor that will carry the WebSocket
/// handshake. A path or a live process by itself is not proof of ownership.
final class UnixPeer: Sendable {
    private let fd: Int32
    private let reads = DispatchQueue(label: "LongRun.Unix.read", qos: .utility)
    private let writes = DispatchQueue(label: "LongRun.Unix.write", qos: .utility)

    init(endpoint: Endpoint) throws {
        guard endpoint.validSocket(), endpoint.pid > 1 else { throw CodexIssue.ownership }
        let path = endpoint.socket.path.utf8CString
        var address = sockaddr_un()
        let size = MemoryLayout<sockaddr_un>.size
        guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw CodexIssue.ownership }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(size)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            path.withUnsafeBytes { bytes in buffer.copyMemory(from: bytes) }
        }
        let handle = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard handle >= 0 else { throw TransportError.unavailable }
        var singleOwner = false
        defer { if !singleOwner { Darwin.close(handle) } }
        guard fcntl(handle, F_SETFD, FD_CLOEXEC) == 0,
            fcntl(handle, F_SETNOSIGPIPE, 1) == 0
        else { throw TransportError.unavailable }
        let status = withUnsafePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(handle, $0, socklen_t(size)) }
        }
        var owner: uid_t = 0, group: gid_t = 0, pid: pid_t = 0
        var bytes = socklen_t(MemoryLayout<pid_t>.size)
        guard status == 0, getpeereid(handle, &owner, &group) == 0, owner == getuid(),
            getsockopt(handle, SOL_LOCAL, LOCAL_PEERPID, &pid, &bytes) == 0, pid == endpoint.pid
        else {
            throw CodexIssue.ownership
        }
        singleOwner = true
        fd = handle
    }

    func cancel() { shutdown(fd, SHUT_RDWR) }
    deinit { Darwin.close(fd) }

    func read() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                reads.async { [self] in
                    var data = Data(count: 65536)
                    let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                    guard count > 0 else { continuation.resume(throwing: TransportError.closed); return }
                    data.count = count
                    continuation.resume(returning: data)
                }
            }
        } onCancel: {
            cancel()
        }
    }

    func write(_ data: Data) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                writes.async { [self] in
                    let ok = data.withUnsafeBytes { buffer -> Bool in
                        guard let base = buffer.baseAddress else { return true }
                        var written = 0
                        while written < buffer.count {
                            let n = Darwin.write(fd, base.advanced(by: written), buffer.count - written)
                            if n == -1 && errno == EINTR { continue }
                            guard n > 0 else { return false }
                            written += n
                        }
                        return true
                    }
                    if ok { continuation.resume() } else { continuation.resume(throwing: TransportError.closed) }
                }
            }
        } onCancel: {
            cancel()
        }
    }
}

import Foundation
import LongRunCore

/// One per authenticated desktop connection. Leave the native request intact
/// so Codex can reject busy threads and unload a subscribed thread itself.
@MainActor final class ArchiveRelay {
    private let workspace: GuardWorkspace
    private let endpoint: Endpoint
    private var requests = ArchiveFrames()
    private var responses = ArchiveFrames()
    private var pending: [RemoteRequestID: (action: ArchiveAction, until: ContinuousClock.Instant)] = [:]

    init(workspace: GuardWorkspace, endpoint: Endpoint) {
        self.workspace = workspace
        self.endpoint = endpoint
    }

    func fromDesktop(_ bytes: Data) -> Data {
        var output = Data()
        for frame in requests.consume(bytes, masked: true) {
            output += frame.raw
            guard let text = frame.text, text.range(of: Data("archive".utf8)) != nil,
                  let request = try? JSONSerialization.jsonObject(with: text) as? JSON,
                  let key = RemoteWire.identifier(request["id"]),
                  let method = request["method"] as? String, method == "thread/archive" || method == "thread/unarchive",
                  let params = request["params"] as? JSON, params.count == 1,
                  let id = params["threadId"] as? String, UUID(uuidString: id) != nil else { continue }
            // Large native restore responses can go straight through the stream.
            let now = ContinuousClock.now
            pending = pending.filter { $0.value.until > now }
            guard pending.count < 64, pending.removeValue(forKey: key) == nil else { continue }
            pending[key] = (ArchiveAction(thread: id, restore: method == "thread/unarchive"), now + .seconds(30))
        }
        return output
    }

    func fromServer(_ bytes: Data) async -> Data {
        var output = Data()
        for frame in responses.consume(bytes, masked: false) {
            guard !pending.isEmpty, let text = frame.text,
                  let reply = try? JSONSerialization.jsonObject(with: text) as? JSON, reply["method"] == nil,
                  let id = reply["id"], let key = RemoteWire.identifier(id),
                  let (action, until) = pending.removeValue(forKey: key), until > .now,
                  let error = reply["error"] as? JSON, action.isDirectoryError(error),
                  let result = try? await workspace.archive(action, endpoint: endpoint),
                  let response = try? ArchiveFrames.encode(["id": id, "result": result]),
                  let notice = try? ArchiveFrames.encode(["method": action.notification, "params": ["threadId": action.thread]])
            else {
                output += frame.raw
                continue
            }
            output += response
            output += notice
        }
        return output
    }
}

extension ArchiveAction {
    func isDirectoryError(_ error: JSON) -> Bool {
        guard let message = error["message"] as? String, let code = error["code"] as? Int else { return false }
        let directory = restore ? "archived" : "sessions"
        return (code == -32600 && message.hasPrefix("rollout path `") && message.hasSuffix("must be in \(directory) directory"))
            || (code == -32603 && message.contains("failed to resolve \(directory) directory `"))
    }
}

/// The transport is a byte stream. Inspect only small, complete text messages.
/// Stream large, fragmented, control and extension frames through unchanged.
struct ArchiveFrames {
    private var buffer = Data()
    private var passthrough: UInt64 = 0

    mutating func consume(_ bytes: Data, masked: Bool) -> [(raw: Data, text: Data?)] {
        buffer += bytes
        var frames = [(Data, Data?)]()
        while !buffer.isEmpty {
            if passthrough > 0 {
                let n = Int(min(passthrough, UInt64(buffer.count)))
                frames.append((buffer.prefix(n), nil))
                buffer.removeFirst(n)
                passthrough -= UInt64(n)
                continue
            }
            guard buffer.count >= 2 else { break }
            let i = buffer.startIndex
            let flag = buffer[i + 1]
            let size = flag & 127
            let extra = size == 127 ? 8 : size == 126 ? 2 : 0
            let hasMask = flag & 128 != 0
            let header = 2 + extra + (hasMask ? 4 : 0)
            guard buffer.count >= header else { break }
            let length = extra == 0 ? UInt64(size) : buffer[(i + 2)..<(i + 2 + extra)].reduce(UInt64(0)) {
                ($0 << 8) | UInt64($1)
            }
            guard length <= 4096, hasMask == masked, buffer[i] == 0x81 else {
                frames.append((buffer.prefix(header), nil))
                buffer.removeFirst(header)
                passthrough = length
                continue
            }
            let count = header + Int(length)
            guard buffer.count >= count else { break }
            let raw = buffer.prefix(count)
            var payload = Data(raw.dropFirst(header))
            if masked {
                let key = i + header - 4
                for j in payload.indices { payload[j] ^= buffer[key + j % 4] }
            }
            frames.append((raw, payload))
            buffer.removeFirst(count)
        }
        return frames
    }

    static func encode(_ message: JSON) throws -> Data {
        let body = try JSONSerialization.data(withJSONObject: message)
        var frame = Data([0x81])
        if body.count < 126 {
            frame.append(UInt8(body.count))
        } else if body.count <= 65535 {
            frame.append(126)
            withUnsafeBytes(of: UInt16(body.count).bigEndian) { frame.append(contentsOf: $0) }
        } else {
            frame.append(127)
            withUnsafeBytes(of: UInt64(body.count).bigEndian) { frame.append(contentsOf: $0) }
        }
        return frame + body
    }
}

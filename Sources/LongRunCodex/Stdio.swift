import Foundation
import LongRunCore

/// For short-lived logins and quota checks. The server gets EOF if the parent
/// exits unexpectedly. An independent desktop keeps its separate Unix backend.
final class Stdio: Sendable {
    let output: FileHandle
    let input: FileHandle
    let frames: AsyncStream<Data>
    private let producer: AsyncStream<Data>.Continuation

    init(configure process: Process) {
        let incoming = Pipe()
        let outgoing = Pipe()
        input = incoming.fileHandleForWriting
        output = outgoing.fileHandleForReading
        process.standardInput = incoming
        process.standardOutput = outgoing
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingOldest(128))
        frames = stream
        producer = continuation
        output.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
            } else if case .dropped = continuation.yield(data) {
                handle.readabilityHandler = nil
                continuation.finish()
            }
        }
    }

    func send(_ data: Data) throws {
        guard data.count < 8192 else { throw CodexIssue.incompatible }
        try input.write(contentsOf: data + Data([10]))
    }

    func end() {
        try? input.close()
        output.readabilityHandler = nil
        producer.finish()
    }
}

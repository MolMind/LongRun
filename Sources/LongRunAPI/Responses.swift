import Foundation
import LongRunCore

typealias Object = [String: Any]

package struct APIMember {
    package let id: UUID
    package let available: Bool
    package let reset: Date?
    package init(id: UUID, available: Bool, reset: Date?) {
        self.id = id
        self.available = available
        self.reset = reset
    }
}

struct APIError: Error {
    let status: Int
    let code: String
    let reset: Date?
    init(_ status: Int, _ code: String, reset: Date? = nil) {
        self.status = status
        self.code = code
        self.reset = reset
    }
}

enum Attempt: Equatable {
    case accepted, deniedBeforeExecution, possiblyExecuted, outputStarted
}

struct Context {
    let source: UUID
    let conversation: String?
    let call: String?
    let expires: Date
    var resultAccepted = false
}

struct Reply {
    let object: Object
    let stream: Bool
    let events: [Object]
}

/// Local deterministic fixtures only. This module has no Codex adapter, model URL or upstream credentials.
@MainActor final class FixturePool {
    var members: (Date) -> [APIMember] = { _ in [] }
    var contexts = [String: Context]()
    // Keep a digest for the lifetime of this service. A source removal or
    // response expiry must not silently route a named conversation elsewhere.
    var conversations = [String: UUID]()
    // The fixtures support stateless fallback only before the first response.
    var simulate: ((UUID) -> Attempt)?

    func clear() {
        contexts.removeAll()
        conversations.removeAll()
    }

    func handle(_ data: Data, now: Date) throws -> Reply {
        func isFlag(_ value: Any?) -> Bool {
            guard let number = value as? NSNumber else { return value == nil }
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        }
        guard let request = try? JSONSerialization.jsonObject(with: data) as? Object,
            request["model"] as? String == "longrun-mock",
            request["input"] is String || request["input"] is [Object],
            isFlag(request["stream"])
        else { throw APIError(400, "invalid_mock_request") }
        guard isFlag(request["background"]), request["background"] as? Bool != true else {
            throw APIError(400, "background_not_supported")
        }
        let previousID = request["previous_response_id"] as? String
        let conversation = request["conversation"] as? String ?? (request["conversation"] as? Object)?["id"] as? String
        guard (request["previous_response_id"] == nil || previousID != nil),
            (request["conversation"] == nil || conversation != nil),
            previousID == nil || conversation == nil, (conversation?.utf8.count ?? 1) <= 128,
            conversation?.isEmpty != true
        else { throw APIError(400, "invalid_context") }
        contexts = contexts.filter { $0.value.expires > now }
        let name = conversation.map { PrivateFiles.fingerprint($0) }
        guard contexts.count < 2048,
            conversations.count < 2048 || name == nil || name.flatMap({ conversations[$0] }) != nil
        else { throw APIError(503, "mock_context_limit") }
        let previous = previousID.flatMap { contexts[$0] }
        if previousID != nil && previous == nil { throw APIError(404, "unknown_previous_response") }
        let pinned = previous?.source ?? name.flatMap { conversations[$0] }
        let outputs = (request["input"] as? [Object] ?? []).filter { $0["type"] as? String == "function_call_output" }
        if !outputs.isEmpty {
            guard outputs.count == 1, outputs.first?["output"] is String,
                let call = outputs.first?["call_id"] as? String,
                previous?.call == call
            else { throw APIError(400, "unknown_tool_call") }
            if previous?.resultAccepted == true { throw APIError(409, "tool_result_already_accepted") }
        }
        let tools = request["tools"] as? [Object] ?? []
        guard
            request["tools"] == nil
                || (request["tools"] is [Object]
                    && tools.allSatisfy({
                        $0["type"] as? String == "function" && $0["name"] is String
                    }))
        else { throw APIError(400, "unsupported_mock_tool") }
        let function = tools.first { $0["type"] as? String == "function" }?["name"] as? String
        if let function, function.range(of: "^[a-zA-Z0-9_-]{1,64}$", options: .regularExpression) == nil {
            throw APIError(400, "invalid_function_name")
        }
        let tool = outputs.isEmpty && request["tool_choice"] as? String != "none" ? function : nil
        let eligible = members(now).filter { pinned == nil || $0.id == pinned }
        guard !eligible.isEmpty else { throw APIError(409, "source_unavailable") }
        var chosen: UUID?
        for member in eligible.filter(\.available).prefix(2) {
            switch simulate?(member.id) ?? .accepted {
            case .accepted: chosen = member.id
            case .deniedBeforeExecution: continue
            case .possiblyExecuted, .outputStarted:
                throw APIError(502, "outcome_unknown_no_retry")
            }
            break
        }
        guard let chosen else {
            throw APIError(429, "quota_exhausted", reset: eligible.compactMap(\.reset).min())
        }
        let id = "resp_" + UUID().uuidString
        let call = tool == nil ? nil : "call_" + UUID().uuidString
        let key = previous?.conversation ?? name
        if !outputs.isEmpty, let previousID { contexts[previousID]?.resultAccepted = true }
        contexts[id] = Context(source: chosen, conversation: key, call: call, expires: now + 3600)
        if let key { conversations[key] = chosen }
        let stream = request["stream"] as? Bool ?? false
        let text = outputs.isEmpty ? "LongRun 本机模拟响应" : "已收到模拟工具结果"
        return Self.make(id: id, at: now, previous: previousID, text: text, tool: tool, call: call, stream: stream)
    }

    private static func make(
        id: String, at date: Date, previous: String?, text: String, tool: String?, call: String?, stream: Bool
    ) -> Reply {
        var events = [Object]()
        func emit(_ type: String, _ values: Object) {
            guard stream else { return }
            events.append(values.merging(["type": "response." + type, "sequence_number": events.count]) { _, b in b })
        }
        var response: Object = [
            "id": id, "object": "response", "created_at": Int(date.timeIntervalSince1970), "model": "longrun-mock",
            "status": "in_progress", "previous_response_id": previous as Any? ?? NSNull(), "output": [Object](),
            "error": NSNull(), "incomplete_details": NSNull(), "parallel_tool_calls": false,
            "tools": [Object](), "tool_choice": "auto", "metadata": ["mode": "local_fixture"],
        ]
        emit("created", ["response": response])
        emit("in_progress", ["response": response])
        let itemID = (call == nil ? "msg_" : "fc_") + UUID().uuidString
        var item: Object = ["id": itemID, "status": "in_progress"]
        var fields: Object = ["item_id": itemID, "output_index": 0]
        if let tool, let call {
            item["type"] = "function_call"
            item["call_id"] = call
            item["name"] = tool
            item["arguments"] = ""
            emit("output_item.added", ["output_index": 0, "item": item])
            item["arguments"] = "{}"
            emit("function_call_arguments.delta", fields.merging(["delta": "{}"]) { _, b in b })
            emit("function_call_arguments.done", fields.merging(["arguments": "{}", "name": tool]) { _, b in b })
        } else {
            item["type"] = "message"
            item["role"] = "assistant"
            item["content"] = [Object]()
            emit("output_item.added", ["output_index": 0, "item": item])
            var part: Object = ["type": "output_text", "text": "", "annotations": [String](), "logprobs": [String]()]
            fields["content_index"] = 0
            emit("content_part.added", fields.merging(["part": part]) { _, b in b })
            let half = text.count / 2
            for fragment in [String(text.prefix(half)), String(text.dropFirst(half))] {
                emit("output_text.delta", fields.merging(["delta": fragment, "logprobs": [String]()]) { _, b in b })
            }
            part["text"] = text
            item["content"] = [part]
            emit("output_text.done", fields.merging(["text": text, "logprobs": [String]()]) { _, b in b })
            emit("content_part.done", fields.merging(["part": part]) { _, b in b })
        }
        item["status"] = "completed"
        emit("output_item.done", ["output_index": 0, "item": item])
        response["output"] = [item]
        response["status"] = "completed"
        response["completed_at"] = Int(date.timeIntervalSince1970)
        emit("completed", ["response": response])
        return Reply(object: response, stream: stream, events: events)
    }
}

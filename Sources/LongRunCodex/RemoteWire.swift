import Foundation
import LongRunCore

/// This codec never constructs a turn/start, a session permission or a policy amendment.
enum RemoteWire {
    static func identifier(_ raw: Any?) -> RemoteRequestID? {
        if let text = raw as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .string(text)
        }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            !CFNumberIsFloatType(number), let id = number as? Int64
        else { return nil }
        return .integer(id)
    }

    static func response(_ id: RemoteRequestID, decision: RemoteDecision) throws -> Data {
        let raw: Any =
            switch id {
            case .integer(let value): value
            case .string(let value): value
            }
        let result: JSON =
            switch decision {
            case .answers(let answers): ["answers": answers.mapValues { ["answers": $0] }]
            case .approve: ["decision": "accept"]
            case .reject: ["decision": "decline"]
            case .cancel: ["decision": "cancel"]
            }
        return try JSONSerialization.data(withJSONObject: ["id": raw, "result": result] as JSON)
    }

    private struct Question: Decodable {
        let id: String
        let question: String
        let header: String
        let options: [RemoteQuestion.Option]?
        let isOther: Bool?
        let isSecret: Bool?
    }

    private static func present(_ field: Any?) -> Bool { field != nil && !(field is NSNull) }

    static func prompt(
        method: String, id: RemoteRequestID, params: JSON, sessionID: String, target: Target,
        generation: UUID, filePreview: String? = nil, mayApprove: Bool = true
    ) throws -> RemotePrompt? {
        guard params["threadId"] as? String == target.thread,
            let turn = params["turnId"] as? String, let item = params["itemId"] as? String
        else { return nil }
        let kind: RemotePromptKind
        let title: String
        let body: String
        var questions = [RemoteQuestion]()
        var allowed = [RemoteDecision]()
        switch method {
        case "item/tool/requestUserInput":
            guard params["isBlocking"] == nil || params["isBlocking"] as? Bool == true,
                let raw = params["questions"] as? [JSON], !raw.isEmpty
            else { return nil }
            let values = try JSONDecoder().decode([Question].self, from: JSONSerialization.data(withJSONObject: raw))
            guard !values.contains(where: { $0.isSecret == true }) else { return nil }
            questions = values.map {
                RemoteQuestion(
                    id: $0.id, header: $0.header, question: $0.question, options: $0.options ?? [],
                    isOther: $0.isOther == true || $0.options == nil)
            }
            kind = .question
            title = values[0].header
            body = values.map(\.question).joined(separator: "\n")
        case "item/commandExecution/requestApproval":
            guard !present(params["networkApprovalContext"]), !present(params["additionalPermissions"]),
                !present(params["kind"]) || params["kind"] as? String == "command",
                !present(params["environmentId"]) || params["environmentId"] as? String == "local",
                let command = params["command"] as? String, !command.isEmpty,
                let cwd = params["cwd"] as? String, cwd.hasPrefix("/"),
                PrivateFiles.fingerprint(URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path) == target.workspace
            else { return nil }
            kind = .commandApproval
            title = "命令审批"
            body = [command, cwd, params["reason"] as? String].compactMap { $0 }.joined(separator: "\n")
            if present(params["availableDecisions"]) {
                guard let choices = params["availableDecisions"] as? [Any] else { return nil }
                allowed = choices.compactMap { value in
                    switch value as? String {
                    case "accept": .approve
                    case "decline": .reject
                    case "cancel": .cancel
                    default: nil
                    }
                }
                guard !allowed.isEmpty else { return nil }
            } else {
                allowed = [.approve, .reject, .cancel]
            }
        case "item/fileChange/requestApproval":
            guard !present(params["grantRoot"]) else { return nil }
            kind = .fileApproval
            title = "文件审批"
            body = [filePreview, params["reason"] as? String].compactMap { $0 }.joined(separator: "\n")
            // An approval request by itself does not include the patch. A join can miss item/started.
            allowed = filePreview == nil ? [.reject, .cancel] : [.approve, .reject, .cancel]
        default: return nil
        }
        if kind != .question && !mayApprove {
            allowed.removeAll { $0 == .approve }
            guard !allowed.isEmpty else { return nil }
        }
        let data = try JSONSerialization.data(withJSONObject: params, options: .sortedKeys)
        let revision = PrivateFiles.fingerprint(
            generation.uuidString, sessionID, target.id, method, try JSONEncoder().encode(id).base64EncodedString(),
            data.base64EncodedString(), filePreview ?? "")
        return RemotePrompt(
            requestID: id, sessionID: sessionID, target: target, turnID: turn, itemID: item, kind: kind, title: title,
            body: body, questions: questions, allowedDecisions: allowed, revision: revision)
    }

    static func filePreview(_ raw: Any?, workspace: URL) -> String? {
        guard let changes = raw as? [JSON], !changes.isEmpty else { return nil }
        var parts = [String]()
        for change in changes {
            guard let kind = change["kind"] as? JSON, let type = kind["type"] as? String,
                ["add", "update", "delete"].contains(type),
                let path = change["path"] as? String, withinWorkspace(path, workspace),
                let diff = change["diff"] as? String
            else { return nil }
            var destination = ""
            if present(kind["move_path"]) {
                guard let path = kind["move_path"] as? String, withinWorkspace(path, workspace) else { return nil }
                destination = " → " + path
            }
            parts.append("\(type) \(path)\(destination)\n\(diff)")
        }
        return parts.joined(separator: "\n")
    }

    private static func withinWorkspace(_ path: String, _ workspace: URL) -> Bool {
        guard path.hasPrefix("/"), !path.contains("\0"), !path.split(separator: "/").contains("..") else {
            return false
        }
        let root = workspace.resolvingSymlinksInPath().path
        let file = URL(fileURLWithPath: path)
        let parent = file.deletingLastPathComponent().resolvingSymlinksInPath().path
        return (parent == root || parent.hasPrefix(root + "/"))
            && file.resolvingSymlinksInPath().path.hasPrefix(root + "/")
    }
}

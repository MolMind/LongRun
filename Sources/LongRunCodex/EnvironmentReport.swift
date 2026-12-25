import Darwin
import Foundation
import LongRunCore

/// Only values safe to show in the current panel. Raw configuration (including
/// environment variables), instruction bodies and tool descriptions never leave
/// the adapter. An inventory does not imply that a particular turn used it.
package struct EnvironmentReport: Sendable, Equatable {
    package let model: String?
    package let effort: String?
    package let approval: String?
    package let sandbox: String?
    package let instructions: Bool?
    package let enabledSkills: Int?
    package let skillErrors: Int?
    package let configuredServers: Int?

    package init(
        model: String?, effort: String?, approval: String?, sandbox: String?,
        instructions: Bool?, enabledSkills: Int?, skillErrors: Int?, configuredServers: Int?
    ) {
        self.model = model
        self.effort = effort
        self.approval = approval
        self.sandbox = sandbox
        self.instructions = instructions
        self.enabledSkills = enabledSkills
        self.skillErrors = skillErrors
        self.configuredServers = configuredServers
    }

    static func decode(_ config: JSON, skills: JSON?, instructions: Bool?) -> Self {
        let requested = config["model"] as? String
        // A custom value could be a URL, path or secret. Only render known
        // model identifier syntax. All other free-form config stays private.
        let model = requested.flatMap { value -> String? in
            guard value.utf8.count <= 64,
                value.range(of: #"^(gpt-|codex-|o[0-9])[a-z0-9._-]+$"#, options: .regularExpression) == value
                    .startIndex..<value.endIndex
            else {
                return nil
            }
            return value
        }
        let effort = ["none": "无", "minimal": "最低", "low": "低", "medium": "中", "high": "高", "xhigh": "极高"]
        let approval = ["on-request": "按需审批", "untrusted": "不受信任时审批", "on-failure": "失败时审批", "never": "从不请求"]
        let sandbox = ["read-only": "只读", "workspace-write": "工作区可写", "danger-full-access": "完全访问"]
        let entries = skills?["skills"] as? [JSON]
        let enabled = entries?.compactMap { $0["enabled"] as? Bool }
        let servers = config["mcp_servers"] as? JSON
        return Self(
            model: model, effort: effort[config["model_reasoning_effort"] as? String ?? ""],
            approval: approval[config["approval_policy"] as? String ?? ""],
            sandbox: sandbox[config["sandbox_mode"] as? String ?? ""], instructions: instructions,
            enabledSkills: entries?.count == enabled?.count ? enabled?.filter { $0 }.count : nil,
            skillErrors: (skills?["errors"] as? [JSON])?.count,
            configuredServers: servers?.count)
    }

    static func hasInstructions(in profile: ProfileHome) -> Bool? {
        var unknown = false
        for directory in [profile.home, profile.work] {
            for name in ["AGENTS.override.md", "AGENTS.md"] {
                var file = stat()
                guard lstat(directory.appending(path: name).path, &file) == 0 else {
                    if errno != ENOENT { unknown = true }
                    continue
                }
                guard file.st_mode & S_IFMT == S_IFREG, file.st_uid == getuid() else {
                    unknown = true
                    continue
                }
                if file.st_size > 0 { return true }
            }
        }
        return unknown ? nil : false
    }
}

extension CodexConnection {
    func inspectEnvironment() async throws -> EnvironmentReport {
        let response = try await request(
            "config/read",
            [
                "includeLayers": false, "excludeOrigins": true, "cwd": profile.work.path,
            ])
        guard let config = response["config"] as? JSON,
            config["cli_auth_credentials_store"] as? String == profile.store
        else { throw CodexIssue.isolated }
        let list = try? await request("skills/list", ["cwds": [profile.work.path], "forceReload": false])
        try Task.checkCancellation()
        let entry = (list?["data"] as? [JSON])?.first { item in
            guard let raw = item["cwd"] as? String else { return false }
            return URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
                == profile.work.resolvingSymlinksInPath().path
        }
        return .decode(config, skills: entry, instructions: EnvironmentReport.hasInstructions(in: profile))
    }
}

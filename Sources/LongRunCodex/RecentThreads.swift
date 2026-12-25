import Foundation
import LongRunCore

package struct RecentThread: Sendable {
    package let target: Target
    package let title: String
    package let project: String
    package let created: Date
    package let recent: Date
    package let observation: Observation?
    package var usageQueried = false
    package var totalTokens: Int?

    init?(_ row: JSON, identity: Identity, turn: JSON? = nil) {
        guard let id = row["id"] as? String, UUID(uuidString: id) != nil,
              let cwd = row["cwd"] as? String, !cwd.isEmpty,
              let createdAt = row["createdAt"] as? Double,
              row["ephemeral"] as? Bool == false,
              (row["parentThreadId"] as? String) == nil, (row["attachedToThreadId"] as? String) == nil,
              let source = row["source"] as? String, ["vscode", "appServer", "cli"].contains(source)
        else { return nil }
        target = Target(environment: .daily, host: PrivateFiles.fingerprint("local", identity.owner),
                        account: identity.workspace.map { PrivateFiles.fingerprint($0) } ?? identity.owner,
                        workspace: PrivateFiles.fingerprint(cwd), thread: id)
        project = cwd.split(separator: "/").last.map(String.init) ?? "其他项目"
        created = Date(timeIntervalSince1970: createdAt)
        recent = Date(timeIntervalSince1970: row["recencyAt"] as? Double ?? row["updatedAt"] as? Double ?? createdAt)
        let name = (row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        title = name.isEmpty ? "未命名会话 · " + String(id.suffix(6)) : name
        if let turn, let turnID = turn["id"] as? String {
            let status = row["status"] as? JSON ?? [:]
            // This separate reader cannot assert live execution in another process.
            let activity = ThreadDecoder.activity(status["type"] as? String == "notLoaded" ? ["type": "idle"] : status, turn: turn)
            observation = Observation(target: target, turn: turnID, activity: activity, time: Date(),
                                      completedAt: (turn["completedAt"] as? Double).map(Date.init(timeIntervalSince1970:)))
        } else { observation = nil }
    }
}

extension Accounts {
    package func recentThreads(cursor: String? = nil, watching: [Target] = [],
                               usage: [String: UsageCursor]? = nil) async throws -> ([RecentThread], String?) {
        try await withLocalReader(history: true) { reader in
            let identity = try await reader.identity()
            var args: JSON = ["currentAccountOnly": false, "modelProviders": [String](), "useStateDbOnly": true, "archived": false,
                              "sortKey": "recency_at", "sortDirection": "desc", "limit": 100,
                              "sourceKinds": ["vscode", "appServer", "cli"]]
            if let cursor { args["cursor"] = cursor }
            if !watching.isEmpty { args["includedThreadIds"] = watching.map(\.thread) }
            let page = try await reader.request("thread/list", args)
            guard let rows = page["data"] as? [JSON] else { throw CodexIssue.incompatible }
            var result = [RecentThread]()
            for row in rows {
                guard let thread = RecentThread(row, identity: identity) else { continue }
                if watching.isEmpty {
                    result.append(thread)
                } else if watching.contains(thread.target) {
                    let data = try? await reader.request("thread/turns/list", [
                        "threadId": thread.target.thread, "itemsView": "notLoaded", "limit": 1, "deferImages": true])
                    let turn = (data?["data"] as? [JSON])?.first
                    result.append(RecentThread(row, identity: identity, turn: turn) ?? thread)
                }
            }
            if let sample = reader.usageSample(in: result.compactMap(\.observation), cursors: usage),
               let index = result.firstIndex(where: { $0.target == sample.target }) {
                result[index].usageQueried = true
                result[index].totalTokens = await reader.readUsage(for: sample.target)
            }
            guard try await reader.identity() == identity else { throw CodexIssue.identity }
            return (result.sorted { $0.recent > $1.recent }, page["nextCursor"] as? String)
        }
    }
}

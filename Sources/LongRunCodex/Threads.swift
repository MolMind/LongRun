import Foundation
import LongRunCore

/// Keep only the label for this panel session. Never store previews, inputs or tool output.
package struct LiveThread: Sendable {
    package let project: String
    package let title: String
    package let observation: Observation
    package let created: Date
    package var recent: Date
    package var usageOnly = false
    package var usage: ThreadUsage?

    package init(title: String, observation: Observation, created: Date, directory: String = "") {
        self.project = directory.split(separator: "/").last.map(String.init) ?? "其他项目"
        self.title = title
        self.observation = observation
        self.created = created
        self.recent = created
    }
}

enum ThreadDecoder {
    static func tokenTotal(_ response: JSON, for thread: String) -> Int? {
        guard let usage = response["threadUsage"] as? JSON, usage["threadId"] as? String == thread,
            let groups = usage["groups"] as? [JSON], !groups.isEmpty else { return nil }
        var sum = 0
        for group in groups {
            guard let value = group["totalTokens"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                let count = value as? Int, count >= 0, count <= 1_000_000_000_000 - sum else { return nil }
            sum += count
        }
        return sum
    }

    static func belongsToApp(_ thread: JSON, since launch: Date, isolated: Bool = false) -> Bool {
        guard let originator = thread["originator"] as? String,
            originator == "Codex Desktop" || (isolated && originator == "longrun"),
            let source = thread["source"] as? String, ["appServer", "vscode"].contains(source),
            thread["parentThreadId"] is NSNull, thread["attachedToThreadId"] is NSNull,
            thread["forkedFromId"] is NSNull, thread["ephemeral"] as? Bool == false,
            let created = thread["createdAt"] as? Double,
            created >= floor(launch.timeIntervalSince1970),
            let id = thread["id"] as? String, UUID(uuidString: id) != nil,
            let cwd = thread["cwd"] as? String, !cwd.isEmpty
        else { return false }
        return true
    }

    static func matches(_ thread: JSON, target: Target) -> Bool {
        guard belongsToApp(thread, since: .distantPast, isolated: target.environment != .daily),
            thread["id"] as? String == target.thread,
            let cwd = thread["cwd"] as? String else { return false }
        return PrivateFiles.fingerprint(cwd) == target.workspace
    }

    static func authorizationFailureEnd(_ turn: JSON) -> Date? {
        guard turn["status"] as? String == "failed",
              (turn["error"] as? JSON)?["codexErrorInfo"] as? String == "unauthorized",
              let end = turn["completedAt"] as? Double, end.isFinite, end > 0 else { return nil }
        return Date(timeIntervalSince1970: end)
    }

    static func idleWithoutFlags(_ status: JSON) -> Bool {
        status["type"] as? String == "idle"
            && (status["activeFlags"] == nil || (status["activeFlags"] as? [String])?.isEmpty == true)
    }

    static func activity(_ status: JSON, turn: JSON) -> Activity {
        switch status["type"] as? String {
        case "active":
            let flags = status["activeFlags"] as? [String] ?? []
            if flags.contains("waitingOnApproval") { return .approval }
            if flags.contains("waitingOnUserInput") { return .answer }
            return .activeUnverified
        case "idle", "systemError":
            if status["type"] as? String == "systemError", turn["status"] as? String != "failed" { return .unknown }
            switch turn["status"] as? String {
            case "completed": return .ended
            case "interrupted": return .stopped
            case "failed":
                if (turn["error"] as? JSON)?["codexErrorInfo"] as? String == "usageLimitExceeded",
                    let end = turn["completedAt"] as? Double, end > 0
                {
                    // A second connection sees no retry events. A final failed turn with
                    // an end timestamp permits waiting only. No submit token is supplied.
                    return .exhausted(willRetry: false, terminal: true)
                }
                return .unknown
            default: return .unknown
            }
        default: return .unknown
        }
    }

    static func receipt(_ turn: JSON, matching id: UUID) -> UUID? {
        guard let items = turn["items"] as? [JSON] else { return nil }
        for item in items where item["type"] as? String == "userMessage" {
            if let value = item["clientId"] as? String, UUID(uuidString: value) == id { return id }
        }
        return nil
    }
}

package struct ThreadUsage: Sendable {
    package let total: Int?
    package let source: UsageSource

    package init(_ total: Int?, source: UsageSource) {
        self.total = total
        self.source = source
    }
}

extension CodexChannel {
    func usageSamples(in observations: [Observation], cursors: [String: UsageCursor]?, home: URL?) async -> [String: ThreadUsage] {
        guard let cursors else { return [:] }
        let now = Date()
        let due = observations.compactMap { observation -> (Target, Date)? in
            let target = observation.target
            guard let cursor = cursors[target.id] ?? cursors[target.windowUsageID] else {
                return (target, .distantPast)
            }
            return cursor.queryPriority(for: observation, at: now).map { (target, $0) }
        }.sorted { $0.1 < $1.1 }.prefix(32).map(\.0)
        guard !due.isEmpty else { return [:] }
        var samples = [String: ThreadUsage]()
        if let home {
            let totals = await Task.detached(priority: .utility) { IndexedUsage.read(due, in: home) }.value
            samples = totals.mapValues { ThreadUsage($0, source: .index) }
        }
        // Limit the optional API to one fallback. A transiently busy index
        // should not force a new baseline.
        var requested = false
        for target in due where samples[target.id] == nil {
            let cursor = cursors[target.id] ?? cursors[target.windowUsageID]
            if cursor?.permitsEstimate(at: now) == false {
                samples[target.id] = ThreadUsage(nil, source: .index)
            } else if !requested {
                requested = true
                samples[target.id] = ThreadUsage(await readUsage(for: target), source: .estimate)
            }
        }
        return samples
    }

    func readUsage(for target: Target) async -> Int? {
        let response = try? await request("account/usage/read", ["threadId": target.thread], timeout: 2)
        return response.flatMap { ThreadDecoder.tokenTotal($0, for: target.thread) }
    }

    func list(_ method: String, args: JSON = [:]) async throws -> [Any] {
        var cursor: String?
        var result = [Any]()
        var seen = Set<String>()
        repeat {
            var query = args
            if let cursor { query["cursor"] = cursor }
            query["limit"] = 100
            let page = try await request(method, query)
            guard let data = page["data"] as? [Any] else { throw CodexIssue.incompatible }
            result.append(contentsOf: data)
            cursor = page["nextCursor"] as? String
            if let cursor, !seen.insert(cursor).inserted { throw CodexIssue.incompatible }
        } while cursor != nil
        return result
    }

    func observeThreads(_ account: Profile, environment: Target.Environment, host: String, launch: Date,
                        receipts: [String: UUID], usage: [String: UsageCursor]?, tracked: Set<Target>,
                        requireIdleQueues: Bool, usageHome: URL? = nil, guardGranted: Date? = nil) async throws -> [LiveThread] {
        let identity = try await identity()
        guard identity.owner == account.owner, let workspace = identity.workspace,
            PrivateFiles.fingerprint(workspace) == account.account
        else { throw CodexIssue.identity }
        guard let loaded = try await list("thread/loaded/list") as? [String] else { throw CodexIssue.incompatible }
        if requireIdleQueues, Set(loaded) != Set(tracked.map(\.thread)) { throw CodexIssue.ownership }
        var result = [LiveThread]()
        for index in stride(from: 0, to: loaded.count, by: 100) {
            let ids = Array(loaded[index..<min(loaded.count, index + 100)])
            var args: JSON = [
                    "currentAccountOnly": environment != .daily && tracked.isEmpty, "includedThreadIds": ids,
                    "sourceKinds": ["vscode", "appServer"], "useStateDbOnly": true,
                ]
            if environment == .daily { args["archived"] = false }
            let raw = try await list("thread/list", args: args)
            guard let threads = raw as? [JSON] else { throw CodexIssue.incompatible }
            for thread in threads {
                guard let id = thread["id"] as? String, ids.contains(id), let cwd = thread["cwd"] as? String,
                    let created = thread["createdAt"] as? Double, let status = thread["status"] as? JSON
                else { continue }
                let target = Target(
                    environment: environment, host: host,
                    account: account.account, workspace: PrivateFiles.fingerprint(cwd), thread: id)
                // A verified transfer can predate this process. Keep the launch
                // boundary for every thread outside the exact persisted binding.
                let earliest = tracked.contains(target) ? Date.distantPast : launch
                let verified = ThreadDecoder.belongsToApp(thread, since: earliest, isolated: environment != .daily)
                let usageOnly = !verified && environment != .daily && usage?[target.windowUsageID] != nil
                    && ThreadDecoder.belongsToApp(thread, since: .distantPast, isolated: true)
                guard verified || usageOnly else { continue }
                let intent = receipts[target.id]
                let page = try await request(
                    "thread/turns/list",
                    [
                        "threadId": id, "limit": 1, "sortDirection": "desc",
                        "itemsView": intent == nil ? "notLoaded" : "full",
                        "deferImages": true,
                    ])
                guard let turn = (page["data"] as? [JSON])?.first, let turnID = turn["id"] as? String else { continue }
                var activity = ThreadDecoder.activity(status, turn: turn)
                let priorLoginFailure: Bool
                if environment == .daily, let grant = guardGranted, let end = ThreadDecoder.authorizationFailureEnd(turn) {
                    priorLoginFailure = end.timeIntervalSince1970 >= created && end < grant && grant <= Date()
                } else {
                    priorLoginFailure = false
                }
                // A state-db listing may lag the live turn. Never infer execution
                // from inProgress alone, since the thread may be awaiting approval.
                var liveStatus = status
                if !usageOnly && (priorLoginFailure || activity == .exhausted(willRetry: false, terminal: true) ||
                    status["type"] as? String == "notLoaded" ||
                    (activity == .unknown && turn["status"] as? String == "inProgress")) {
                    let metadata = try await request("thread/read", ["threadId": id, "includeTurns": false])
                    guard let current = metadata["thread"] as? JSON, current["id"] as? String == id,
                        current["cwd"] as? String == cwd,
                        ThreadDecoder.belongsToApp(current, since: earliest, isolated: environment != .daily),
                        let currentStatus = current["status"] as? JSON
                    else { continue }
                    liveStatus = currentStatus
                    activity = ThreadDecoder.activity(currentStatus, turn: turn)
                }
                if activity == .activeUnverified, (liveStatus["activeFlags"] as? [String])?.isEmpty == true,
                   turn["status"] as? String == "inProgress" { activity = .running }
                var input = Observation.Input.unavailable
                let idleFailure = priorLoginFailure && ThreadDecoder.idleWithoutFlags(liveStatus)
                if requireIdleQueues || idleFailure || activity == .exhausted(willRetry: false, terminal: true) {
                    let queue = try? await request("thread/queue/list", ["threadId": id, "limit": 1])
                    if requireIdleQueues, (queue?["data"] as? [Any])?.isEmpty != true { throw CodexIssue.ownership }
                    if let data = queue?["data"] as? [Any], !data.isEmpty { input = .queued }
                    if idleFailure, (queue?["data"] as? [Any])?.isEmpty == true {
                        input = .clear
                        activity = .priorAuthorizationFailure
                    }
                }
                let sample = Observation(
                    target: target, turn: turnID, activity: activity,
                    time: Date(), input: input, receipt: intent.flatMap { ThreadDecoder.receipt(turn, matching: $0) },
                    completedAt: (turn["completedAt"] as? TimeInterval).map(Date.init(timeIntervalSince1970:)))
                let title = (thread["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let date = Date(timeIntervalSince1970: created)
                let fallback = "任务窗口 · " + date.formatted(date: .omitted, time: .standard)
                result.append(.init(title: title.isEmpty ? fallback : title, observation: sample, created: date, directory: cwd))
                result[result.count - 1].usageOnly = usageOnly
                result[result.count - 1].recent = Date(timeIntervalSince1970: thread["recencyAt"] as? Double ?? thread["updatedAt"] as? Double ?? created)
            }
        }
        if usage != nil {
            let samples = await usageSamples(in: result.map(\.observation), cursors: usage, home: usageHome)
            for i in result.indices { result[i].usage = samples[result[i].observation.target.id] }
        }
        guard try await self.identity() == identity else { throw CodexIssue.identity }
        return result.sorted { $0.created < $1.created }
    }
}

extension CodexConnection {
    func observe(_ account: Profile, receipts: [String: UUID], usage: [String: UsageCursor]? = nil,
                 tracked: Set<Target> = [], requireIdleQueues: Bool = false) async throws -> [LiveThread] {
        guard let launch = endpoint.launched, endpoint.desktop != nil else { throw CodexIssue.ownership }
        return try await observeThreads(account, environment: .isolated(profile.id), host: endpoint.instance.uuidString,
                                        launch: launch, receipts: receipts, usage: usage, tracked: tracked,
                                        requireIdleQueues: requireIdleQueues, usageHome: profile.home)
    }
}

extension Accounts {
    package func observeMain(_ account: Profile, requireIdle: Bool = false, tracked: Set<Target> = [],
                             usage: [String: UsageCursor]? = nil, guardGranted: Date? = nil) async throws -> [LiveThread] {
        try await localChannel(history: true, switching: false, proxy: true) { channel in
            try await channel.observeThreads(account, environment: .daily, host: PrivateFiles.fingerprint("local", account.owner),
                                             launch: .distantPast, receipts: [:], usage: usage, tracked: tracked,
                                             requireIdleQueues: requireIdle, usageHome: Self.dailyHome, guardGranted: guardGranted)
        }
    }


    package func observe(_ account: Profile, receipts: [String: UUID], usage: [String: UsageCursor]? = nil,
                         tracked: Set<Target> = [], requireIdleQueues: Bool = false) async throws -> [LiveThread] {
        guard let endpoint = Desktop.running(account.id) else { throw CodexIssue.ownership }
        return try await use(account.id) { session in
            guard session.endpoint.instance == endpoint.instance else { throw CodexIssue.ownership }
            return try await session.observe(account, receipts: receipts, usage: usage,
                                             tracked: tracked, requireIdleQueues: requireIdleQueues)
        }
    }
}

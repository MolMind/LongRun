import Foundation
import LongRunCore

package struct MainTurn: Identifiable, Equatable, Sendable {
    package let id: String
    package let title: String
    let turn: String
    let workspace: String
    let owner: String
    let account: String
}

extension CodexChannel {
    private func mainMetadata(_ id: String) async throws -> JSON {
        let reply = try await request("thread/read", ["threadId": id, "includeTurns": false])
        guard let row = reply["thread"] as? JSON, row["id"] as? String == id else { throw CodexIssue.mainChanged }
        return row
    }

    private func lastMainTurn(_ id: String) async throws -> JSON {
        let page = try await request("thread/turns/list", [
            "threadId": id, "limit": 1, "itemsView": "notLoaded", "sortDirection": "desc", "deferImages": true])
        guard let turn = (page["data"] as? [JSON])?.first else { throw CodexIssue.mainChanged }
        return turn
    }

    private func checkQueue(_ id: String) async throws {
        let queue = try await request("thread/queue/list", ["threadId": id, "limit": 1])
        guard (queue["data"] as? [Any])?.isEmpty == true else { throw CodexIssue.mainChanged }
    }

    func activeMainTurns(guardDiscovery: Bool = false) async throws -> [MainTurn] {
        guard let ids = try await list("thread/loaded/list") as? [String],
              Set(ids).count == ids.count else { throw CodexIssue.mainChanged }
        if ids.isEmpty { return [] }
        let user = try await identity()
        guard let account = user.workspace else { throw CodexIssue.mainChanged }
        var result = [MainTurn]()
        for id in ids {
            let row = try await mainMetadata(id)
            guard let status = row["status"] as? JSON else { throw CodexIssue.mainChanged }
            try await checkQueue(id)
            if status["type"] as? String == "idle" { continue }
            // Reattaching a guard to the same account does not close it. A
            // quota failure must not make the guard selection page unusable.
            if guardDiscovery, status["type"] as? String == "systemError",
               ThreadDecoder.belongsToApp(row, since: .distantPast),
               ThreadDecoder.activity(status, turn: try await lastMainTurn(id)) == .exhausted(willRetry: false, terminal: true) {
                continue
            }
            guard status["type"] as? String == "active", (status["activeFlags"] as? [String])?.isEmpty == true,
                  ThreadDecoder.belongsToApp(row, since: .distantPast), let cwd = row["cwd"] as? String
            else { throw CodexIssue.mainChanged }
            let turn = try await lastMainTurn(id)
            guard turn["status"] as? String == "inProgress", let turnID = turn["id"] as? String, !turnID.isEmpty
            else { throw CodexIssue.mainChanged }
            let title = row["name"] as? String ?? ""
            result.append(MainTurn(id: id, title: title.isEmpty ? "会话 · " + id.suffix(6) : title, turn: turnID,
                                   workspace: PrivateFiles.fingerprint(cwd), owner: user.owner,
                                   account: PrivateFiles.fingerprint(account)))
        }
        guard try await identity() == user else { throw CodexIssue.mainChanged }
        return result.sorted { $0.id < $1.id }
    }

    private func interrupted(_ item: MainTurn) async throws -> Bool {
        let row = try await mainMetadata(item.id)
        guard ThreadDecoder.belongsToApp(row, since: .distantPast), let cwd = row["cwd"] as? String,
              PrivateFiles.fingerprint(cwd) == item.workspace else { throw CodexIssue.mainChanged }
        let last = try await lastMainTurn(item.id)
        guard last["id"] as? String == item.turn else { throw CodexIssue.mainChanged }
        return last["status"] as? String == "interrupted" && (row["status"] as? JSON)?["type"] as? String == "idle"
    }

    private func terminal(_ item: Observation) async throws -> Bool {
        let row = try await mainMetadata(item.target.thread)
        guard ThreadDecoder.matches(row, target: item.target), let status = row["status"] as? JSON
        else { throw CodexIssue.mainChanged }
        let last = try await lastMainTurn(item.target.thread)
        guard item.requiresHandoff, last["id"] as? String == item.turn else { return false }
        return ThreadDecoder.activity(status, turn: last) == (item.activity == .running ? .stopped : item.activity)
    }

    func interruptMain(_ selected: [MainTurn], validate: () throws -> Void) async throws {
        guard !selected.isEmpty, try await activeMainTurns() == selected else { throw CodexIssue.mainChanged }
        for (index, item) in selected.enumerated() {
            guard try await activeMainTurns() == Array(selected.dropFirst(index)) else { throw CodexIssue.mainChanged }
            try validate()
            _ = try await request("turn/interrupt", ["threadId": item.id, "turnId": item.turn])
            for _ in 0..<60 {
                if try await interrupted(item) { break }
                try await Task.sleep(for: .milliseconds(150))
            }
            guard try await interrupted(item) else { throw CodexIssue.mainChanged }
        }
        guard try await activeMainTurns().isEmpty else { throw CodexIssue.mainChanged }
    }

    private func continueMain(thread: String, turn: String, retryJoin: Bool = false, validate: () throws -> Void,
                              ready: () async throws -> Bool) async throws {
        func join() async throws {
            try validate()
            let joined = try await request("thread/resume", ["threadId": thread, "excludeTurns": true])
            guard (joined["thread"] as? JSON)?["id"] as? String == thread else { throw CodexIssue.mainChanged }
            try await checkQueue(thread)
            guard try await ready() else { throw CodexIssue.mainChanged }
        }
        // The previous server may still be releasing its thread. Only retry
        // attachment. A lost turn/start reply is never safe to replay.
        do { try await join() }
        catch let error as CodexIssue where retryJoin && (error == .rejected || error == .timeout) {
            try await Task.sleep(for: .milliseconds(250))
            try await join()
        }
        try validate()
        let response = try await request("turn/start", [
            "threadId": thread, "clientUserMessageId": UUID().uuidString,
            "input": [JSON]()])
        guard let next = response["turn"] as? JSON, let id = next["id"] as? String,
              id != turn, !id.isEmpty, next["status"] as? String == "inProgress"
        else { throw CodexIssue.mainChanged }
    }

    func resumeMain(_ selected: [MainTurn], to profile: Profile, validate: () throws -> Void) async throws {
        guard !selected.isEmpty, profile.source == nil, try await currentMainMember([profile]) != nil else {
            throw CodexIssue.mainIdentity
        }
        var attempted = false
        do {
            for item in selected {
                let row = try await mainMetadata(item.id)
                guard let cwd = row["cwd"] as? String, PrivateFiles.fingerprint(cwd) == item.workspace,
                      try await interrupted(item) else { throw CodexIssue.mainChanged }
                attempted = true
                try await continueMain(thread: item.id, turn: item.turn, validate: validate) {
                    try await self.interrupted(item)
                }
            }
        } catch {
            if attempted { throw CodexIssue.mainInterrupted }
            throw error
        }
    }

    /// Reopen interrupted desktop threads after a regular account switch.
    /// This restores the selected conversations in the new client without
    /// creating a new user turn. Quota rotation uses resumeMain instead so a
    /// guarded task continues automatically.
    func reopenMain(_ selected: [MainTurn], to profile: Profile, validate: () throws -> Void) async throws {
        guard !selected.isEmpty, profile.source == nil, try await currentMainMember([profile]) != nil else {
            throw CodexIssue.mainIdentity
        }
        for item in selected {
            let row = try await mainMetadata(item.id)
            guard let cwd = row["cwd"] as? String, PrivateFiles.fingerprint(cwd) == item.workspace,
                  try await interrupted(item), try await currentMainMember([profile]) != nil
            else { throw CodexIssue.mainChanged }
            try await checkQueue(item.id)
            try validate()
            let joined = try await request("thread/resume", ["threadId": item.id, "excludeTurns": true])
            guard (joined["thread"] as? JSON)?["id"] as? String == item.id else {
                throw CodexIssue.mainChanged
            }
            try await checkQueue(item.id)
            try validate()
        }
    }

    func resumeMain(_ selected: [Observation], to profile: Profile, validate: () throws -> Void) async throws {
        guard selected.allSatisfy({ $0.target.environment == .daily }) else { throw CodexIssue.mainChanged }
        try await resumeGuard(selected, to: profile, validate: validate)
    }

    func resumeGuard(_ selected: [Observation], to profile: Profile, validate: () throws -> Void) async throws {
        guard !selected.isEmpty, profile.source == nil, try await currentMainMember([profile]) != nil else {
            throw CodexIssue.mainIdentity
        }
        guard selected.allSatisfy(\.requiresHandoff),
              Set(selected.map { $0.target.thread }).count == selected.count else { throw CodexIssue.mainChanged }
        var incomplete = false
        for item in selected {
            try validate()
            guard try await currentMainMember([profile]) != nil else { throw CodexIssue.mainIdentity }
            do {
                try await continueMain(thread: item.target.thread, turn: item.turn, retryJoin: true, validate: validate) {
                    guard try await self.currentMainMember([profile]) != nil else { return false }
                    return try await self.terminal(item)
                }
            } catch let issue as CodexIssue where [.mainChanged, .rejected, .timeout].contains(issue) {
                // The destination already owns every one-shot claim. A busy
                // queue on one thread must not strand all subsequent threads.
                try validate()
                incomplete = true
            } catch {
                throw CodexIssue.mainInterrupted
            }
        }
        if incomplete { throw CodexIssue.mainInterrupted }
    }


}

extension Accounts {
    package func loadedMainIDs(_ source: Profile, endpoint: Endpoint) async throws -> Set<String> {
        try await localChannel(history: true, switching: false, proxy: true) { channel in
            guard Desktop.mainEndpoint() == endpoint, try await channel.currentMainMember([source]) != nil,
                  let ids = try await channel.list("thread/loaded/list") as? [String],
                  try await channel.currentMainMember([source]) != nil, Desktop.mainEndpoint() == endpoint
            else { throw CodexIssue.mainChanged }
            return Set(ids)
        }
    }

    package func verifyMainAccount(_ profile: Profile) async throws {
        guard Desktop.mainEndpoint() != nil else { throw CodexIssue.mainControl }
        try await localChannel(history: false, switching: false, proxy: true) { channel in
            guard try await channel.currentMainMember([profile]) != nil else { throw CodexIssue.mainIdentity }
        }
    }

    package func runningMainTurns(guardDiscovery: Bool = false) async throws -> [MainTurn] {
        guard Desktop.mainEndpoint() != nil else { throw CodexIssue.mainControl }
        return try await localChannel(history: true, switching: false, proxy: true) {
            try await $0.activeMainTurns(guardDiscovery: guardDiscovery)
        }
    }

    package func interruptMain(_ selected: [MainTurn], validate: @escaping () throws -> Void) async throws {
        guard let endpoint = Desktop.mainEndpoint() else { throw CodexIssue.mainControl }
        try await localChannel(history: true, switching: true, proxy: true) { channel in
            try await channel.interruptMain(selected) {
                guard Desktop.mainEndpoint() == endpoint else { throw CodexIssue.mainControl }
                try validate()
            }
        }
    }

    package func reopenMain(_ selected: [MainTurn], to profile: Profile,
                            validate: @escaping () throws -> Void) async throws {
        guard let endpoint = Desktop.mainEndpoint() else { throw CodexIssue.mainControl }
        try await localChannel(history: true, switching: true, proxy: true) { channel in
            try await channel.reopenMain(selected, to: profile) {
                guard Desktop.mainEndpoint() == endpoint else { throw CodexIssue.mainControl }
                try validate()
            }
        }
    }

    package func resumeMain(_ selected: [Observation], to profile: Profile,
                            validate: @escaping () throws -> Void) async throws {
        guard let endpoint = Desktop.mainEndpoint() else { throw CodexIssue.mainControl }
        try await localChannel(history: true, switching: true, proxy: true) { channel in
            try await channel.resumeMain(selected, to: profile) {
                guard Desktop.mainEndpoint() == endpoint else { throw CodexIssue.mainControl }
                try validate()
            }
        }
    }
}

extension CodexChannel {
    private func checkRotationInventory(_ events: [Observation], source: Profile) async throws {
        guard try await currentMainMember([source]) != nil,
              let ids = try await list("thread/loaded/list") as? [String],
              ids.count == events.count, Set(ids).count == ids.count,
              Set(ids) == Set(events.map { $0.target.thread })
        else { throw CodexIssue.mainChanged }
    }

    private func checkRotationTurn(_ event: Observation, source: Profile, stopped: Bool) async throws -> Bool {
        let id = event.target.thread
        let row = try await mainMetadata(id)
        guard ThreadDecoder.matches(row, target: event.target), let status = row["status"] as? JSON,
              event.target.account == source.account, !event.turn.isEmpty,
              event.input != .queued, event.input != .editing else { throw CodexIssue.mainChanged }
        try await checkQueue(id)
        let turn = try await lastMainTurn(id)
        guard turn["id"] as? String == event.turn else { throw CodexIssue.mainChanged }
        if event.activity == .priorAuthorizationFailure {
            guard event.target.environment == .daily, event.input == .clear,
                  let end = ThreadDecoder.authorizationFailureEnd(turn) else { return false }
            return ThreadDecoder.idleWithoutFlags(status) && end == event.completedAt && end <= event.time
        }
        if event.activity == .running {
            if stopped { return ThreadDecoder.activity(status, turn: turn) == .stopped }
            return status["type"] as? String == "active" && (status["activeFlags"] as? [String])?.isEmpty == true
                && turn["status"] as? String == "inProgress"
        }
        return event.activity.permitsRestart && ThreadDecoder.activity(status, turn: turn) == event.activity
    }

    /// Only a guard rotation carries evidence for a terminal quota failure.
    /// Manual and phone switches still require the ordinary idle check.
    func verifyMainBeforeClose(rotation: [Observation]?, source: Profile?) async throws {
        guard let rotation else {
            guard try await activeMainTurns().isEmpty else { throw CodexIssue.mainChanged }
            return
        }
        guard let source, rotation.allSatisfy({
            $0.target.environment == .daily && $0.target.host == PrivateFiles.fingerprint("local", source.owner)
        }) else { throw CodexIssue.mainChanged }
        try await verifyStoppedRotation(rotation, source: source)
    }

    private func verifyStoppedRotation(_ events: [Observation], source: Profile) async throws {
        try await checkRotationInventory(events, source: source)
        for event in events {
            guard try await checkRotationTurn(event, source: source, stopped: true) else { throw CodexIssue.mainChanged }
        }
        try await checkRotationInventory(events, source: source)
    }

    /// Check the complete loaded set before any write, and wait for the exact
    /// interrupted turns before permitting a restart or a destination start.
    func stopForRotation(_ events: [Observation], source: Profile, beforeInterrupt: () -> Void = {},
                         acknowledged: (Observation) throws -> Void = { _ in }, validate: () throws -> Void) async throws {
        try await checkRotationInventory(events, source: source)
        // A lone running turn is checked immediately before interrupt below.
        for event in events where events.count > 1 || event.activity != .running {
            guard try await checkRotationTurn(event, source: source, stopped: false) else { throw CodexIssue.mainChanged }
        }
        for event in events where event.activity == .running {
            guard try await currentMainMember([source]) != nil, try await checkRotationTurn(event, source: source, stopped: false)
            else { throw CodexIssue.mainChanged }
            try validate()
            beforeInterrupt()
            _ = try await request("turn/interrupt", ["threadId": event.target.thread, "turnId": event.turn])
            try acknowledged(event)
        }
        for event in events where event.activity == .running {
            for _ in 0..<60 {
                try validate()
                if try await checkRotationTurn(event, source: source, stopped: true) { break }
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        try await verifyStoppedRotation(events, source: source)
        try validate()
    }
}

extension Accounts {
    package func stopForRotation(_ events: [Observation], source: Profile, endpoint: Endpoint?,
                                 beforeInterrupt: @escaping () -> Void, acknowledged: @escaping (Observation) throws -> Void,
                                 validate: @escaping () throws -> Void) async throws {
        if let endpoint {
            try await use(source.id) { channel in
                guard channel.endpoint == endpoint else { throw CodexIssue.ownership }
                try await channel.stopForRotation(events, source: source, beforeInterrupt: beforeInterrupt,
                                                  acknowledged: acknowledged, validate: validate)
            }
        } else {
            guard let main = Desktop.mainEndpoint() else { throw CodexIssue.mainControl }
            try await localChannel(history: true, switching: true, proxy: true) { channel in
                try await channel.stopForRotation(events, source: source, beforeInterrupt: beforeInterrupt, acknowledged: acknowledged) {
                    guard Desktop.mainEndpoint() == main else { throw CodexIssue.mainControl }
                    try validate()
                }
            }
        }
    }
}

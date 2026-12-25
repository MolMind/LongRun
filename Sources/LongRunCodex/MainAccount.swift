import Foundation
import LongRunCore

struct MainLogin: Equatable {
    let session: String
    let workspace: String

    static func match(_ response: JSON, profile: Profile) -> Self? {
        for row in response["sessions"] as? [JSON] ?? [] {
            guard let user = row["userId"] as? String, PrivateFiles.fingerprint(user) == profile.owner,
                  let id = row["sessionId"] as? String, !id.isEmpty,
                  row["isActive"] as? Bool == true || response["supportsChatgptAccountSwitching"] as? Bool == true
            else { continue }
            for item in row["workspaces"] as? [JSON] ?? [] {
                guard let workspace = item["accountId"] as? String,
                      PrivateFiles.fingerprint(workspace) == profile.account,
                      item["isDeactivated"] as? Bool != true, item["canAccessWithSession"] as? Bool != false
                else { continue }
                return Self(session: id, workspace: workspace)
            }
        }
        return nil
    }
}

extension CodexChannel {
    func currentMainMember(_ candidates: [Profile]) async throws -> Profile? {
        let user: Identity
        do { user = try await identity() } catch CodexIssue.login { return nil }
        let members = candidates.filter { $0.owner == user.owner && $0.source == nil }
        guard !members.isEmpty else { return nil }
        let account: String
        if let workspace = user.workspace {
            account = PrivateFiles.fingerprint(workspace)
        } else {
            account = try await readLimits(for: user).account
        }
        return members.first { $0.account == account }
    }

    func mainSessions() async throws -> JSON {
        do { return try await request("accountSession/list", ["refreshWorkspaceMetadata": true]) }
        catch CodexIssue.rejected { return [:] }
    }

    func startMainLogin(sessions: JSON) async throws -> JSON {
        if sessions["supportsChatgptAccountSwitching"] as? Bool == true {
            do { return try await request("accountSession/add", ["switchToAddedAccount": false]) }
            catch CodexIssue.rejected { /* This server only accepts standard browser sign-in. */ }
        }
        return try await request("account/login/start", ["type": "chatgpt"])
    }

    func selectMainMember(_ candidates: [Profile], replacing previous: Profile?,
                          open: ((URL) -> Bool)?, validate: (Profile) throws -> Void) async throws -> Profile {
        guard let profile = candidates.first, candidates.allSatisfy({ $0.source == nil }) else {
            throw CodexIssue.ownership
        }
        if previous == nil, let active = try await currentMainMember(candidates) {
            try validate(active)
            return active
        }
        let sessions = try await mainSessions()
        var login = MainLogin.match(sessions, profile: profile)
        if login == nil, previous == nil, let open {
            try validate(profile)
            let pending = try await startMainLogin(sessions: sessions)
            try await completeLogin(pending, open: open)
            if try await currentMainMember([profile]) != nil { return profile }
            login = try await MainLogin.match(mainSessions(), profile: profile)
            guard login != nil else { throw CodexIssue.mainIdentity }
        }
        guard let login else { throw CodexIssue.localLogin }
        if let previous, try await currentMainMember([previous]) == nil { throw CodexIssue.identity }
        try validate(profile)
        _ = try await request("accountSession/switch", [
            "sessionId": login.session, "accountId": login.workspace, "allowBrowserLogin": false])
        guard try await currentMainMember([profile]) != nil else { throw CodexIssue.mainIdentity }
        return profile
    }
}

extension Accounts {
    @discardableResult
    package func selectMainAccount(_ candidates: [Profile], replacing previous: Profile? = nil, open: ((URL) -> Bool)?,
                                   validate: (Profile) throws -> Void) async throws -> Profile {
        do {
            return try await localChannel(history: false, switching: true, proxy: true, allowFallback: previous == nil) { channel in
                try await channel.selectMainMember(candidates, replacing: previous, open: open, validate: validate)
            }
        } catch CodexIssue.rejected { throw CodexIssue.mainLoginUnavailable }
    }
}

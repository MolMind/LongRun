import Foundation
import LongRunCore

/// Discovery only. Never request sign-in, sign-out, or an account change
/// on a user's live App Server. InstanceSwitch owns default-login updates.
extension CodexChannel {
    func currentMainMember(_ candidates: [Profile]) async throws -> Profile? {
        let user: Identity
        do { user = try await identity() } catch CodexIssue.login { return nil }
        let members = candidates.filter { $0.owner == user.owner && ($0.source == nil || $0.source == .linkedCodex) }
        guard !members.isEmpty else { return nil }
        let account: String
        if let workspace = user.workspace {
            account = PrivateFiles.fingerprint(workspace)
        } else {
            account = try await readLimits(for: user).account
        }
        return members.first { $0.account == account }
    }
}

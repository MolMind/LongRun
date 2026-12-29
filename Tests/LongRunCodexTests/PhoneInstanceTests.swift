import Foundation
import Testing
import LongRunCore
@testable import LongRunCodex

@MainActor
struct PhoneInstanceTests {
    let route = PairingRoute(id: "pair", version: 1, revocationVersion: 0, scopeDigest: "fixture")

    private func fixture() throws -> (Book, WatchState, ResourcePool, Target) {
        var book = Book()
        let pool = try book.create(name: "Guard")
        let active = Profile(owner: "A", account: "workspaceA", name: "First", poolID: pool.id)
        let candidate = Profile(owner: "B", account: "workspaceB", name: "Second", poolID: pool.id)
        let other = Profile(owner: "C", account: "workspaceC", name: "Other")
        var linked = Profile(owner: "D", account: "workspaceD", name: "Linked", poolID: pool.id)
        linked.source = .linkedCodex
        book.accounts = [active, candidate, other, linked]
        let host = PrivateFiles.fingerprint("local", active.owner)
        let target = Target(environment: .daily, host: host, account: active.account, workspace: "project", thread: "raw-thread-1")
        var state = WatchState()
        try state.bindCodex(pool: pool.id, environmentID: pool.environmentID, environment: .daily, host: host,
                            account: active.account, accountID: active.id, at: Date())
        try state.attach(target, to: pool.id, at: Date())
        return (book, state, pool, target)
    }

    @Test func mainSwitchNeedsMacOptInExactGrantAndPool() throws {
        var (book, state, pool, _) = try fixture()
        let a = book.accounts[0], b = book.accounts[1], outside = book.accounts[2]
        let endpoint = UUID()
        func main(_ unavailable: Set<UUID> = []) -> PhoneCatalog.Main? {
            PhoneCatalog.Main(book: book, watch: state, active: a.id, endpoint: endpoint, unavailable: unavailable)
        }
        #expect(main() == nil)
        let guardEntry = try #require(state.guards[pool.id])
        try state.allowPhoneSwitch(true, for: guardEntry)
        let authorized = try #require(main())
        #expect(authorized.candidates == [b.id])
        #expect(main([b.id])?.candidates.isEmpty == true)
        let cache = RelayProjectionCache()
        let body = cache.snapshot(hostID: "mac", book: book, watch: state, titles: [:], main: authorized)
        let version = cache.catalogVersion
        let rows = try #require(body["accounts"] as? [JSON])
        #expect(rows[0]["isMainAccount"] as? Bool == true && rows[1]["canSwitchMain"] as? Bool == true)
        #expect(rows[2]["canSwitchMain"] == nil && rows[3]["canSwitchMain"] == nil)
        let subset = RelayGrant(tenantID: "fixture", relay: URL(string: "wss://example.invalid")!, hostID: "mac",
                                phoneID: "phone", phoneKey: "key", route: route,
                                scopes: ["account.catalog", "pool.read", "account.manage"], phoneAgreementKey: "fake")
        let filtered = try #require(subset.snapshot(body, cards: true, mainSwitch: true)["accounts"] as? [JSON])
        #expect(filtered.allSatisfy { $0["canSwitchMain"] == nil && $0["isMainAccount"] == nil })
        let full = RelayGrant(tenantID: "fixture", relay: URL(string: "wss://example.invalid")!, hostID: "mac",
                              phoneID: "phone", phoneKey: "key", route: route, scopes: PhoneLink.scopes, phoneAgreementKey: "fake")
        let oldClient = try #require(full.snapshot(body, cards: true)["accounts"] as? [JSON])
        #expect(oldClient.allSatisfy { $0["canSwitchMain"] == nil && $0["isMainAccount"] == nil })
        let currentClient = try #require(full.snapshot(body, cards: true, mainSwitch: true)["accounts"] as? [JSON])
        #expect(currentClient[1]["canSwitchMain"] as? Bool == true)
        func apply(_ account: UUID, scopes: [String] = PhoneLink.scopes) throws -> PhoneCatalog.Result {
            let request = PhoneRequest(kind: "catalog.update", phoneID: "phone", route: route, generation: 1,
                payload: ["deviceId": "mac", "pairingId": "pair", "operationId": UUID().uuidString,
                          "expectedVersion": version, "catalogVersion": version,
                          "accountId": account.uuidString, "action": "switchMain"],
                expiresAt: Date() + 20, scopes: scopes, snapshotVersion: cache.catalogVersion)
            return try PhoneCatalog.apply(request, hostID: "mac", version: cache.catalogVersion,
                                          locks: .init(main: authorized), to: &book)
        }
        #expect(try apply(b.id) == .switchMain(b))
        #expect(throws: CodexIssue.self) { _ = try apply(a.id) }
        #expect(throws: CodexIssue.self) { _ = try apply(outside.id) }
        #expect(throws: CodexIssue.self) { _ = try apply(b.id, scopes: subset.scopes) }
        _ = cache.snapshot(hostID: "mac", book: book, watch: state, titles: [:], main: main())
        #expect(cache.catalogVersion == version)
        try state.allowPhoneSwitch(false, for: authorized.binding)
        _ = cache.snapshot(hostID: "mac", book: book, watch: state, titles: [:], main: main())
        #expect(cache.catalogVersion > version)
        #expect(throws: PoolIssue.self) { _ = try apply(b.id) }
    }

    @Test func offersTrackActualTurnAndCannotOutliveRevocation() throws {
        var (book, state, pool, target) = try fixture()
        func lookup() -> PhoneGuard? { PhoneGuard.resolve(target.id, book: book, watch: state) }
        #expect(lookup() == nil)
        func observe(_ turn: String, _ activity: Activity, _ input: Observation.Input = .unavailable) {
            state.records[target.id]?.observe(.init(target: target, turn: turn, activity: activity, time: Date(), input: input))
        }
        observe("turn-one", .running)
        let entry = try #require(lookup())
        let offer = try #require(entry.control(for: state.records[target.id]!))
        #expect(offer.turn == "turn-one" && offer.kind == .pause)
        #expect(PhoneGuard.resolve(target.thread, book: book, watch: state) == nil)
        observe("turn-two", .running)
        #expect(entry.control(for: state.records[target.id]!)?.id != offer.id)
        observe("turn-two", .running, .queued)
        #expect(lookup() == nil)
        observe("turn-two", .running)
        state.pause(target.id)
        #expect(lookup() == nil)
        observe("turn-two", .unknown)
        #expect(lookup() == nil)
        state.revoke(target)
        #expect(throws: PoolIssue.self) { try state.attach(target, to: pool.id, at: Date()) }
        let other = book.accounts[1]
        let host = PrivateFiles.fingerprint("local", other.owner)
        try state.switchCodex(pool: pool.id, accountID: other.id, account: other.account, host: host)
        let new = Target(environment: .daily, host: host, account: other.account, workspace: target.workspace, thread: target.thread)
        #expect(throws: PoolIssue.self) { try state.attach(new, to: pool.id, at: Date()) }
        state.revokeCodex(pool.id)
        try state.bindCodex(pool: pool.id, environmentID: pool.environmentID, environment: .daily, host: target.host,
                            account: target.account, accountID: book.accounts[0].id, at: Date())
        try state.attach(target, to: pool.id, at: Date())
        observe("turn-one", .running)
        let newEntry = try #require(lookup())
        #expect(newEntry.sessionKey != entry.sessionKey)
        #expect(newEntry.control(for: state.records[target.id]!)?.id != offer.id)
    }

    @Test func promptUsesProjectedSessionAndEvidenceNeedsNewState() throws {
        let (_, _, pool, target) = try fixture()
        let prompt = RemotePrompt(requestID: .integer(4), sessionID: "key", target: target, turnID: "turn-1",
            itemID: "item", kind: .commandApproval, title: "Review", allowedDecisions: [.approve, .reject], revision: "rev")
        let offer = PhoneOffer(kind: .approval, turn: prompt.turnID, prompt: prompt)
        func operation(_ session: String) throws -> PhoneOperation {
            let request = PhoneRequest(kind: "decision.submit", phoneID: "phone", route: route, generation: 1,
                payload: ["operationId": UUID().uuidString, "pairingId": "pair", "pairingVersion": 1, "revocationVersion": 0,
                          "sourceDeviceId": "phone", "targetDeviceId": "mac", "codexInstanceId": pool.environmentID.uuidString,
                          "sessionId": session, "turnId": offer.turn, "requestId": offer.id, "expectedRevision": offer.revision,
                          "clientConnectionGeneration": 1, "clientSnapshotVersion": 10, "action": "approve", "normalizedAnswer": JSON()],
                expiresAt: Date() + 30, scopes: PhoneLink.scopes, snapshotVersion: 10)
            return try PhoneOperation.parse(request, hostID: "mac")
        }
        let op = try operation(target.id)
        try offer.validate(op)
        #expect(throws: PhoneOperationError.self) { try offer.validate(operation(target.thread)) }
        let stale: JSON = ["sessionId": target.id, "sourceRevision": 10, "state": "running"]
        #expect(throws: PhoneOperationError.self) { _ = try op.event(session: stale, base: 10) }
        let fresh: JSON = ["sessionId": target.id, "sourceRevision": 13, "state": "running"]
        let result = try op.event(session: fresh, base: 11)
        #expect(result.evidence["sourceRevision"] as? Int == 13)
        #expect(result.message["sessionId"] as? String == target.id)
        #expect(result.message["eventId"] as? String == result.evidence["eventId"] as? String)
    }
}

extension PhoneInstanceTests {
    @Test func lostControlReceiptCannotOfferTheSameWriteAfterRestart() throws {
        var (book, state, pool, target) = try fixture()
        let now = Date()
        let turn = "original"
        let running = Observation(target: target, turn: turn, activity: .running, time: now)
        state.records[target.id]?.observe(running)
        #expect(PhoneGuard.resolve(target.id, book: book, watch: state) != nil)
        #expect(throws: PoolIssue.self) { try state.claimPhoneControl(target, turn: turn, interrupt: false) }
        try state.claimPhoneControl(target, turn: turn, interrupt: true)
        state = try JSONDecoder().decode(WatchState.self, from: JSONEncoder().encode(state))
        #expect(PhoneGuard.resolve(target.id, book: book, watch: state) == nil)
        let binding = try #require(state.guards[pool.id])
        #expect(throws: PoolIssue.self) { try state.claimRotation([running], binding: binding) }
        state.records[target.id]?.observe(Observation(target: target, turn: turn, activity: .stopped, time: now + 1))
        #expect(PhoneGuard.resolve(target.id, book: book, watch: state) != nil)
        try state.claimPhoneControl(target, turn: turn, interrupt: false)
        state = try JSONDecoder().decode(WatchState.self, from: JSONEncoder().encode(state))
        #expect(PhoneGuard.resolve(target.id, book: book, watch: state) == nil)
        #expect(throws: PoolIssue.self) { try state.claimPhoneControl(target, turn: turn, interrupt: false) }
        state.records[target.id]?.observe(Observation(target: target, turn: "new", activity: .running, time: now + 2))
        #expect(PhoneGuard.resolve(target.id, book: book, watch: state) != nil)
    }
}

import XCTest
@testable import LongRun

final class ModelTests: XCTestCase {
    func testSwitchOnlyWithMatchingGrantAndVerifiedNewMain() throws {
        var host = Demo.fixtures(managed: true)[0]
        var snapshot = try XCTUnwrap(host.snapshot)
        XCTAssertThrowsError(try host.prepareAccount(snapshot.accounts[1], action: .switchMain, poolId: nil,
            version: 1, expectedGeneration: 1, now: .now))
        snapshot.snapshotVersion = 2
        snapshot.catalogVersion = 2
        snapshot.accounts[0].isMainAccount = true
        snapshot.accounts[1].canSwitchMain = true
        XCTAssertThrowsError(try snapshot.validate(for: host.binding, now: .now))
        snapshot.accounts[1].poolId = snapshot.accounts[0].poolId
        try snapshot.validate(for: host.binding, now: .now)
        let updated = try Wire.decode(DeviceSnapshot.self, from: Wire.encode(snapshot))
        try host.replace(updated, sequence: 2, validUntil: .distantFuture, now: .now)
        XCTAssertThrowsError(try host.prepareAccount(updated.accounts[1], action: .switchMain, poolId: nil,
            version: 1, expectedGeneration: 1, now: .now))
        let edit = try host.prepareAccount(updated.accounts[1], action: .switchMain, poolId: nil,
            version: 2, expectedGeneration: 1, now: .now)
        snapshot.snapshotVersion = 3
        snapshot.appliedOperationId = edit.operationId
        XCTAssertFalse(edit.confirmed(by: snapshot))
        snapshot.accounts[0].isMainAccount = nil
        snapshot.accounts[1].isMainAccount = true
        snapshot.accounts[1].canSwitchMain = nil
        XCTAssertFalse(edit.confirmed(by: snapshot))
        snapshot.catalogVersion = 3
        try host.replace(snapshot, sequence: 3, validUntil: .distantFuture, now: .now)
        XCTAssertEqual(host.confirmedAccountOperationId, edit.operationId)
        XCTAssertNil(host.pendingAccount)
    }

    func testReorderAndMetadata() throws {
        var host = Demo.fixtures(managed: true)[0]
        let original = try XCTUnwrap(host.snapshot)
        let rows = Array(original.accounts.reversed())
        XCTAssertEqual(try Wire.decode(CatalogAccount.self, from: Wire.encode(rows[0])).harness, "claude")
        XCTAssertNotNil(try Wire.decode(CatalogAccount.self, from: Wire.encode(rows[0])).subscriptionUntil)
        XCTAssertThrowsError(try host.prepareReorder([rows[0],rows[0],rows[1]], version: 1, expectedGeneration: 1, now: .now))
        let edit = try host.prepareReorder(rows, version: 1, expectedGeneration: 1, now: .now)
        XCTAssertFalse(edit.confirmed(by: original))
        try host.simulate(edit)
        XCTAssertEqual(host.snapshot?.accounts, rows)
        XCTAssertEqual(host.confirmedAccountOperationId, edit.operationId)
    }

    private let key = SessionKey(deviceId: "macbook", codexInstanceId: "main", sessionId: "landing")
    private let answer = AnswerInput(action: .answer, answers: ["q1": "侧边栏导航"])

    private func ticket(_ host: DeviceState) throws -> Ticket {
        let prompt = try XCTUnwrap(host.snapshot?.session(key)?.pendingDecision)
        return try XCTUnwrap(host.ticket(for: key, prompt: prompt))
    }

    private func event(_ host: DeviceState, for command: Submission? = nil, base: Int = 1) throws -> SessionEvent {
        var session = try XCTUnwrap(host.snapshot?.session(key))
        session.state = .running
        session.pendingDecision = nil
        session.sourceRevision += 1
        return SessionEvent(
            eventId: "evt", eventType: command?.action.confirmation ?? .stateChanged, deviceId: key.deviceId,
            codexInstanceId: key.codexInstanceId,
            sessionId: key.sessionId, baseSnapshotVersion: base, nextSnapshotVersion: base + 1,
            lastSyncedAt: .now, session: session, operationId: command?.operationId,
            turnId: command?.turnId, requestId: command?.requestId)
    }

    @MainActor
    func testSeparateSameSessionsAcrossDevicesAndInstances() throws {
        let extra = Demo.extra(scopes: Scope.allCases)
        let store = MobileStore(samples: Demo.fixtures() + [extra])
        let pending = store.pending(at: .now)
        XCTAssertEqual(pending.count, 3)
        XCTAssertEqual(Set(pending).count, 3)
        XCTAssertNil(extra.snapshot?.session(key))
        let second = SessionKey(deviceId: extra.id, codexInstanceId: "design", sessionId: "landing")
        XCTAssertEqual(extra.snapshot?.session(second)?.state, .completed)
        XCTAssertFalse(pending.contains(second))
        XCTAssertEqual(store.pending(at: .now.addingTimeInterval(3601)).count, 0)
        store.selectedId = extra.id
        XCTAssertEqual(store.pending(at: .now), pending)
        store.forget(extra.id)
        XCTAssertEqual(store.pending(at: .now).count, 2)
        XCTAssertNil(store.device(extra.id))
    }

    func testSnapshotChecksIDsAndDoesNotMerge() throws {
        var host = Demo.fixtures()[0]
        var snapshot = try XCTUnwrap(host.snapshot)
        snapshot.instances[0].sessions.append(snapshot.instances[0].sessions[0])
        XCTAssertThrowsError(try snapshot.validate(for: host.binding, now: .now))
        snapshot.instances[0].sessions.removeAll()
        snapshot.snapshotVersion += 1
        try host.replace(snapshot, sequence: 2, validUntil: .distantFuture, now: .now)
        XCTAssertNil(host.snapshot?.session(key))
        XCTAssertEqual(host.sessionCount, 0)
        XCTAssertThrowsError(
            try host.replace(Demo.fixtures()[0].snapshot!, sequence: 3, validUntil: .distantFuture, now: .now))
        XCTAssertThrowsError(
            try host.replace(Demo.fixtures()[1].snapshot!, sequence: 3, validUntil: .distantFuture, now: .now))
        XCTAssertEqual(host.sessionCount, 0)
    }

    func testEditorPreservesTypingOnUnrelatedUpdatesAndResetsOnReconnect() throws {
        var host = Demo.fixtures()[0]
        let initial = try ticket(host)
        var snapshot = try XCTUnwrap(host.snapshot)
        snapshot.snapshotVersion += 1
        snapshot.instances[0].sessions[1].quota = 18
        snapshot.instances[0].sessions[1].sourceRevision += 1
        try host.replace(snapshot, sequence: 2, validUntil: .distantFuture, now: .now)
        let updated = try ticket(host)
        XCTAssertEqual(initial.editorID, updated.editorID)
        XCTAssertEqual(host.blocked(initial, now: .now), .stale)
        XCTAssertNil(host.blocked(updated, now: .now))
        try host.authenticate(generation: 2, capabilities: Wire.supported)
        try host.replace(snapshot, sequence: 1, validUntil: .distantFuture, now: .now)
        XCTAssertNotEqual(try ticket(host).editorID, initial.editorID)
    }

    func testCapabilitiesRespectGrantAndRemoteReadOnlyLimit() throws {
        let readOnly = Demo.device("one", "Mac", instances: [], scopes: [.sessions])
        XCTAssertEqual(readOnly.binding.advertisedCapabilities, ["snapshot.v1", "pairing-revoke.v1"])
        var host = Demo.fixtures()[0]
        XCTAssertEqual(host.binding.advertisedCapabilities, ["snapshot.v1", "pairing-revoke.v1", "account.catalog.v1"])
        try host.authenticate(generation: 2, capabilities: readOnly.binding.advertisedCapabilities)
        let incoming = try XCTUnwrap(host.snapshot)
        XCTAssertThrowsError(try host.replace(incoming, sequence: 1, validUntil: .distantFuture, now: .now))
        XCTAssertFalse(host.ready(at: .now))
    }

    func testInvalidQuotaAndCatalogNotGranted() throws {
        let host = Demo.fixtures()[0]
        var snapshot = try XCTUnwrap(host.snapshot)
        snapshot.instances[0].sessions[0].quota = 101
        XCTAssertThrowsError(try snapshot.validate(for: host.binding, now: .now))
        snapshot.instances[0].sessions[0].quota = nil
        try snapshot.validate(for: host.binding, now: .now)
        XCTAssertThrowsError(
            try snapshot.validate(
                for: Demo.device(
                    host.id, host.name, instances: [],
                    scopes: [.sessions]
                ).binding, now: .now))
    }

    func testPoolQuotaSkipsUnavailableAccountsAndCountsConfirmedZero() throws {
        var snapshot = try XCTUnwrap(Demo.fixtures()[1].snapshot)
        let pool = try XCTUnwrap(snapshot.pools.first)
        XCTAssertEqual(snapshot.members(of: pool).count, 2)
        XCTAssertEqual(snapshot.poolQuota(pool), 64)
        snapshot.accounts.removeFirst()
        XCTAssertNil(snapshot.poolQuota(pool))

        func account(_ id: String, _ quota: Int?, _ authorization: CatalogAccount.Authorization = .verified,
                     plan: String = "Plus") -> CatalogAccount {
            .init(accountRecordId: id, displayName: id, planType: plan,
                  localAuthorization: authorization, quota: quota, poolId: pool.id)
        }
        snapshot.accounts = [account("missing", nil), account("unverified", 80, .unknown),
                             account("login", 20, .required), account("key", 100, plan: "API Key")]
        XCTAssertNil(snapshot.poolQuota(pool))
        snapshot.accounts.append(account("empty", 0))
        XCTAssertEqual(snapshot.poolQuota(pool), 0)
        snapshot.accounts[0] = account("missing", 64)
        XCTAssertEqual(snapshot.poolQuota(pool), 32)
    }

    func testWrongBaseGapDuplicateAndNewGeneration() throws {
        var host = Demo.fixtures()[0]
        let original = host.snapshot
        let stale = try ticket(host)
        XCTAssertThrowsError(try host.apply(event(host, base: 9), sequence: 2, validUntil: .distantFuture, now: .now))
        XCTAssertThrowsError(try host.apply(event(host), sequence: 5, validUntil: .distantFuture, now: .now))
        XCTAssertEqual(host.snapshot, original)
        host.failClosed(.resyncRequired)
        XCTAssertThrowsError(try host.prepare(stale, input: answer, now: .now))
        XCTAssertThrowsError(try host.authenticate(generation: 1, capabilities: Wire.supported))
        try host.authenticate(generation: 2, capabilities: Wire.supported)
        XCTAssertFalse(host.ready(at: .now))
        try host.replace(XCTUnwrap(original), sequence: 4, validUntil: .distantFuture, now: .now)
        XCTAssertTrue(host.ready(at: .now))
        XCTAssertThrowsError(try host.prepare(stale, input: answer, now: .now))
        let next = try event(host)
        let delivery = Delivery(sequence: 5, validUntil: .distantFuture, message: .event(next))
        try host.accept(delivery, now: .now)
        try host.accept(delivery, now: .now)
        XCTAssertEqual(host.snapshot?.snapshotVersion, 2)
        XCTAssertNil(host.snapshot?.session(key)?.pendingDecision)
        XCTAssertThrowsError(try host.prepare(stale, input: answer, now: .now))
    }

    func testOfflineExpiredReadOnlyAndStaleNeverPrepareOperation() throws {
        var host = Demo.fixtures()[0]
        let original = try ticket(host)
        host.link = .offline
        XCTAssertThrowsError(try host.prepare(original, input: answer, now: .now))
        host.link = .ready
        XCTAssertThrowsError(try host.prepare(original, input: answer, now: original.prompt.expiresAt))
        host.freshUntil = .distantPast
        XCTAssertThrowsError(try host.prepare(original, input: answer, now: .now))
        host.freshUntil = .distantFuture
        host.capabilities = ["snapshot.v1"]
        XCTAssertThrowsError(try host.prepare(original, input: answer, now: .now))
        XCTAssertTrue(host.record.operations.isEmpty)
        var readOnly = Demo.device(host.id, host.name, instances: host.snapshot!.instances, scopes: [.sessions])
        XCTAssertThrowsError(try readOnly.prepare(original, input: answer, now: .now))
        XCTAssertTrue(readOnly.record.operations.isEmpty)
    }

    func testQuestionSetAndApprovalsCannotBeConfusedWithFollowUps() throws {
        let choice = try ticket(Demo.fixtures()[0]).prompt
        XCTAssertThrowsError(try choice.normalized(.init(action: .answer)))
        XCTAssertThrowsError(try choice.normalized(.init(action: .answer, answers: ["q1": "虚构"])))
        XCTAssertThrowsError(try choice.normalized(.init(action: .answer, answers: ["q1": "顶部导航", "q2": "other"])))
        XCTAssertThrowsError(try choice.normalized(.init(action: .approve)))
        let approval = Demo.prompt("p", kind: .approval, question: "同意？")
        XCTAssertNoThrow(try approval.normalized(.init(action: .reject)))
        XCTAssertThrowsError(try approval.normalized(.init(action: .cancel)))
        XCTAssertThrowsError(try approval.normalized(.init(action: .followUp, message: "批准")))
        let follow = Demo.prompt("f", kind: .followUp, question: "请补充")
        XCTAssertThrowsError(try follow.normalized(.init(action: .followUp, message: "\n")))
        XCTAssertThrowsError(
            try follow.normalized(.init(action: .followUp, message: String(repeating: "x", count: 16_385))))
        XCTAssertEqual(try follow.normalized(.init(action: .followUp, message: "  继续  ")).message, "继续")
        var extra = Demo.extra(scopes: Scope.allCases)
        let other = SessionKey(deviceId: extra.id, codexInstanceId: "design", sessionId: "landing")
        let next = try XCTUnwrap(extra.ticket(for: other, prompt: extra.snapshot!.session(other)!.controls[0]))
        let sent = try extra.prepare(next, input: .init(action: .followUp, message: "下一步"), now: .now)
        XCTAssertNotNil(sent.clientUserMessageId)
        XCTAssertEqual(sent.action, .followUp)
    }

    func testDoubleTapAndDisconnectDoNotResubmit() throws {
        var host = Demo.fixtures()[0]
        let choice = try ticket(host)
        let command = try host.prepare(choice, input: answer, now: .now)
        XCTAssertEqual(command.targetDeviceId, key.deviceId)
        XCTAssertEqual(command.sourceDeviceId, host.binding.phoneDeviceId)
        XCTAssertNil(command.clientUserMessageId)
        XCTAssertThrowsError(try host.prepare(choice, input: answer, now: .now))
        XCTAssertEqual(host.record.operations.count, 1)
        host.failClosed(.offline)
        XCTAssertEqual(host.record.operations.first?.state, .unknown)
        try host.authenticate(generation: 2, capabilities: Wire.supported)
        try host.replace(host.snapshot!, sequence: 3, validUntil: .distantFuture, now: .now)
        XCTAssertThrowsError(try host.prepare(ticket(host), input: answer, now: .now))
        XCTAssertEqual(host.record.operations.count, 1)
        let metadata = try Wire.encode(host.record.operations)
        XCTAssertFalse(String(decoding: metadata, as: UTF8.self).contains("侧边栏"))
    }

    func testObservedRequiresMatchingEventInEitherOrder() throws {
        for eventFirst in [true, false] {
            var host = Demo.fixtures()[0]
            let command = try host.prepare(ticket(host), input: answer, now: .now)
            let change = try event(host, for: command)
            let evidence = Evidence(
                eventId: change.eventId, eventType: change.eventType, operationId: command.operationId,
                turnId: command.turnId,
                requestId: command.requestId, sourceRevision: change.session.sourceRevision)
            let phases: [ReceiptState] = [.relayed, .hostReceived, .validated, .codexAccepted, .observed]
            if eventFirst {
                try host.apply(change, sequence: 2, validUntil: .distantFuture, now: .now)
                XCTAssertEqual(host.record.operations.first?.state, .submitted)
            }
            for (index, phase) in phases.enumerated() {
                let receipt = Receipt(
                    operationId: command.operationId, sourceDeviceId: host.id, codexInstanceId: key.codexInstanceId,
                    sessionId: key.sessionId, turnId: command.turnId, requestId: command.requestId,
                    receiptVersion: index + 1, state: phase,
                    observedEvidence: phase == .observed ? evidence : nil, updatedAt: .now)
                try host.receive(receipt, sequence: host.record.sequence + 1, validUntil: .distantFuture, now: .now)
                if phase == .codexAccepted { XCTAssertEqual(host.record.operations.first?.state, .codexAccepted) }
            }
            if !eventFirst {
                XCTAssertEqual(host.record.operations.first?.state, .codexAccepted)
                try host.apply(change, sequence: host.record.sequence + 1, validUntil: .distantFuture, now: .now)
            }
            XCTAssertEqual(host.record.operations.first?.state, .observed)
        }
    }

    func testFailedTurnOrUnrelatedEvidenceCannotBecomeObserved() throws {
        var host = Demo.fixtures()[0]
        let command = try host.prepare(ticket(host), input: answer, now: .now)
        let next = try event(host, for: command)
        var invalid = next.session
        invalid.state = .failed
        let failure = SessionEvent(
            eventId: "failure", eventType: .requestResolved, deviceId: key.deviceId,
            codexInstanceId: key.codexInstanceId,
            sessionId: key.sessionId, baseSnapshotVersion: 1, nextSnapshotVersion: 2,
            lastSyncedAt: .now, session: invalid, operationId: command.operationId,
            turnId: command.turnId, requestId: command.requestId)
        XCTAssertThrowsError(try host.apply(failure, sequence: 2, validUntil: .distantFuture, now: .now))
        XCTAssertNotEqual(host.record.operations.first?.state, .observed)
        var operation = try XCTUnwrap(host.record.operations.first)
        try operation.record(next)
        operation.state = .codexAccepted
        let other = Evidence(
            eventId: "different", eventType: .requestResolved, operationId: operation.id, turnId: command.turnId,
            requestId: command.requestId, sourceRevision: 2)
        let receipt = Receipt(
            operationId: operation.id, sourceDeviceId: host.id, codexInstanceId: key.codexInstanceId,
            sessionId: key.sessionId, turnId: command.turnId, requestId: command.requestId,
            receiptVersion: 1, state: .observed, observedEvidence: other, updatedAt: .now)
        XCTAssertThrowsError(try operation.receive(receipt))
        XCTAssertNotEqual(operation.state, .observed)
    }

    func testTurnCompletionCannotSubstituteForResolvingARequest() throws {
        var host = Demo.fixtures()[0]
        let command = try host.prepare(ticket(host), input: answer, now: .now)
        var session = try event(host, for: command).session
        session.state = .completed
        session.goalStatus = "仅结束本轮"
        let unrelated = SessionEvent(
            eventId: "finished", eventType: .turnCompleted,
            deviceId: key.deviceId, codexInstanceId: key.codexInstanceId, sessionId: key.sessionId,
            baseSnapshotVersion: 1, nextSnapshotVersion: 2, lastSyncedAt: .now, session: session,
            operationId: command.operationId, turnId: command.turnId, requestId: command.requestId)
        XCTAssertNoThrow(try unrelated.validate())
        XCTAssertThrowsError(try host.apply(unrelated, sequence: 2, validUntil: .distantFuture, now: .now))
        XCTAssertEqual(host.record.operations.first?.state, .submitted)
        XCTAssertNil(host.record.operations.first?.eventEvidence)
        XCTAssertEqual(host.record.sequence, 1)
        session.goalStatus = "\n"
        XCTAssertThrowsError(try session.validate())
    }

    func testPartialOrWrongReceiptNeverClaimsSuccess() throws {
        var host = Demo.fixtures()[0]
        let command = try host.prepare(ticket(host), input: answer, now: .now)
        for (id, phase) in [("macmini", ReceiptState.relayed), ("macbook", .observed)] {
            let receipt = Receipt(
                operationId: command.operationId, sourceDeviceId: id, codexInstanceId: key.codexInstanceId,
                sessionId: key.sessionId, turnId: command.turnId, requestId: command.requestId,
                receiptVersion: 1, state: phase, observedEvidence: nil, updatedAt: .now)
            XCTAssertThrowsError(try host.receive(receipt, sequence: 2, validUntil: .distantFuture, now: .now))
        }
        XCTAssertEqual(host.record.operations.first?.state, .submitted)
        for terminal in ReceiptState.allCases where !terminal.inFlight {
            XCTAssertFalse(terminal.canAdvance(to: .submitted))
            XCTAssertFalse(terminal.canAdvance(to: .observed))
        }
    }

    func testTextDraftSurvivesReconnectButNeverQueuesAndIsRemovedWhenSent() throws {
        var host = Demo.extra(scopes: Scope.allCases)
        let key = SessionKey(deviceId: host.id, codexInstanceId: "main", sessionId: "landing")
        let prompt = try XCTUnwrap(host.snapshot?.session(key)?.pendingDecision)
        let ticket = try XCTUnwrap(host.ticket(for: key, prompt: prompt))
        let input = AnswerInput(action: .answer, answers: ["q1": "保留这段文字"])
        host.updateDraft(input, ticket: ticket, now: .now)
        host.failClosed(.offline)
        XCTAssertEqual(host.record.drafts?.first?.fields, input.answers)
        XCTAssertTrue(host.record.operations.isEmpty)
        let restored = try JSONDecoder().decode(Checkpoint.self, from: JSONEncoder().encode(host.record))
        var reconnected = DeviceState(record: restored)
        try reconnected.authenticate(generation: 2, capabilities: Wire.supported)
        try reconnected.replace(restored.snapshot!, sequence: 1, validUntil: .distantFuture, now: .now)
        XCTAssertEqual(reconnected.record.drafts?.first?.fields, input.answers)
        XCTAssertTrue(reconnected.record.operations.isEmpty)
        XCTAssertThrowsError(try reconnected.prepare(ticket, input: input, now: .now))
        let current = try XCTUnwrap(reconnected.ticket(for: key, prompt: prompt))
        _ = try reconnected.prepare(current, input: input, now: .now)
        XCTAssertTrue(reconnected.record.drafts?.isEmpty ?? true)
        reconnected.updateDraft(input, ticket: current, now: .now)
        XCTAssertTrue(reconnected.record.drafts?.isEmpty ?? true)
    }

    func testNoDraftForApprovalSelectionOrWrongQuestion() throws {
        let choice = try ticket(Demo.fixtures()[0]).prompt
        XCTAssertNil(TextDraft(key: key, prompt: choice, input: answer))
        let approval = Demo.prompt("approval", kind: .approval, question: "确认？")
        XCTAssertNil(TextDraft(key: key, prompt: approval, input: .init(action: .approve, message: "yes")))
        let original = Demo.prompt("f", kind: .followUp, question: "下一步")
        let draft = try XCTUnwrap(TextDraft(key: key, prompt: original, input: .init(message: "继续")))
        XCTAssertFalse(draft.matches(key, Demo.prompt("f", kind: .followUp, question: "新问题")))
        XCTAssertFalse(
            draft.matches(SessionKey(deviceId: "macmini", codexInstanceId: "main", sessionId: "landing"), original))
        XCTAssertTrue(draft.matches(key, original))
    }

    func testTimeoutDoesNotEnableRetryWhileHeartbeatContinues() throws {
        var host = Demo.fixtures()[0]
        let start = Date()
        let choice = try ticket(host)
        _ = try host.prepare(choice, input: answer, now: start)
        XCTAssertFalse(host.expireReceipts(at: start.addingTimeInterval(59)))
        XCTAssertTrue(host.expireReceipts(at: start.addingTimeInterval(60)))
        XCTAssertEqual(host.record.operations.first?.state, .unknown)
        XCTAssertEqual(host.blocked(choice, now: start.addingTimeInterval(61)), .conflict)
        XCTAssertFalse(host.expireReceipts(at: start.addingTimeInterval(90)))
    }

    func testHigherSnapshotVersionMayNotRollBackSession() throws {
        var host = Demo.fixtures()[0]
        var copy = try XCTUnwrap(host.snapshot)
        let updated = try event(host)
        try host.apply(updated, sequence: 2, validUntil: .distantFuture, now: .now)
        copy.snapshotVersion = 3
        copy.lastSyncedAt = .now
        XCTAssertThrowsError(try host.replace(copy, sequence: 3, validUntil: .distantFuture, now: .now))
        copy.instances[0].sessions[0].sourceRevision = updated.session.sourceRevision
        XCTAssertThrowsError(try host.replace(copy, sequence: 3, validUntil: .distantFuture, now: .now))
        XCTAssertNil(host.snapshot?.session(key)?.pendingDecision)
    }

    func testRevocationBeatsPendingSyncAndWrongScopeCannotSubmit() throws {
        var host = Demo.fixtures()[0]
        host.failClosed(.resyncRequired)
        let notice = Revocation(pairingId: host.binding.id, revocationVersion: 1, effectiveAt: .now)
        let revoked = Delivery(sequence: 9, validUntil: .distantFuture, message: .revoked(notice))
        XCTAssertThrowsError(try host.accept(revoked, now: .now)) { error in
            XCTAssertEqual(error as? ClientError, .revoked)
        }
        XCTAssertFalse(Scope.valid([.sessions, .editPools]))
        XCTAssertFalse(Scope.valid([.sessions, .pools]))
        XCTAssertFalse(Scope.valid([.decisions, .controls]))
        XCTAssertFalse(Scope.valid([.sessions, .sessions]))
    }

    func testPoolReceiptRequiresMatchingMembersOnNewSnapshot() throws {
        var host = Demo.fixtures()[0]
        let edit = try host.preparePool(
            id: "studio", name: "创作池", members: ["design"],
            expectedVersion: 1, expectedGeneration: 1, now: .now)
        var mismatch = try XCTUnwrap(host.snapshot)
        mismatch.snapshotVersion += 1
        mismatch.appliedOperationId = edit.operationId
        XCTAssertThrowsError(try host.replace(mismatch, sequence: 2, validUntil: .distantFuture, now: .now))
        XCTAssertNil(host.confirmedPoolOperationId)
        XCTAssertEqual(host.pendingPool, edit)
        try host.simulate(edit)
        XCTAssertEqual(host.confirmedPoolOperationId, edit.operationId)
        XCTAssertNil(host.pendingPool)
        try host.apply(event(host, base: 2), sequence: 3, validUntil: .distantFuture, now: .now)
        XCTAssertEqual(host.confirmedPoolOperationId, edit.operationId)
        host.failClosed(.offline)
        XCTAssertNil(host.confirmedPoolOperationId)
    }

    func testPoolUpdatesAreScopedAndExclusive() throws {
        var host = Demo.fixtures()[0]
        XCTAssertThrowsError(
            try host.preparePool(
                id: nil, name: "创作池", members: [], expectedVersion: 1, expectedGeneration: 1, now: .now))
        XCTAssertThrowsError(
            try host.preparePool(
                id: nil, name: "QA", members: ["home2"], expectedVersion: 1, expectedGeneration: 1, now: .now))
        let edit = try host.preparePool(
            id: nil, name: " QA ", members: ["yu", "design"], expectedVersion: 1, expectedGeneration: 1, now: .now)
        XCTAssertEqual(host.snapshot?.pools.count, 3)
        try host.simulate(edit)
        let snapshot = try XCTUnwrap(host.snapshot)
        let pool = try XCTUnwrap(snapshot.pools.last)
        XCTAssertEqual(pool.name, "QA")
        XCTAssertEqual(snapshot.members(of: pool).count, 2)
        XCTAssertEqual(snapshot.poolQuota(pool), 67)
        XCTAssertEqual(snapshot.members(of: snapshot.pools[0]).count, 0)
        XCTAssertThrowsError(
            try host.preparePool(
                id: pool.id, name: "QA", members: [], expectedVersion: 1, expectedGeneration: 1, now: .now))
    }
}

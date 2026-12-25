#if LONGRUN_RELAY_TEST
    import XCTest
    @testable import LongRun

    /// Only run by Tools/verify-relay.sh, in a new disposable simulator with a transient test CA.
    @MainActor final class RelayTests: XCTestCase {
        private func exchange(code: String, phone: PhoneIdentity) throws -> PairingExchange {
            let port = try XCTUnwrap(ProcessInfo.processInfo.environment["LONGRUN_FIXTURE_PORT"])
            let input = try InviteReference(code: code, address: "wss://127.0.0.1:\(port)")
            return try PairingExchange(reference: input, phone: phone)
        }

        private func pair(_ code: String, phone: PhoneIdentity) async throws -> DeviceBinding {
            let exchange = try exchange(code: code, phone: phone)
            defer { exchange.cancel() }
            let invite = try await exchange.lookup()
            XCTAssertTrue(invite.displayName.hasPrefix("测试 Mac"))
            let binding = try await exchange.accept(Set(invite.scopes))
            XCTAssertEqual(binding.devicePublicKey, invite.devicePublicKey)
            return binding
        }

        private func until(
            _ condition: () -> Bool, seconds: Int = 9,
            file: StaticString = #filePath, line: UInt = #line
        ) async throws {
            let limit = Date().addingTimeInterval(Double(seconds))
            while !condition(), Date() < limit { try await Task.sleep(for: .milliseconds(50)) }
            _ = try XCTUnwrap(condition() ? true : nil, "状态未在期限内到达", file: file, line: line)
        }

        private func attempt(_ code: String, phone: PhoneIdentity, failsWith expected: ClientError) async throws {
            do {
                _ = try await pair(code, phone: phone)
                XCTFail("Unexpected successful pairing")
            } catch {
                XCTAssertEqual(error as? ClientError, expected)
            }
        }

        func testWSSWithTwoHostsAndResync() async throws {
            let store = MobileStore()
            let phone = try XCTUnwrap(store.phone)
            XCTAssertTrue(store.devices.isEmpty)
            store.resume()
            defer { store.suspend() }
            try await attempt("EXPIRE", phone: phone, failsWith: .expired)
            try await attempt("REJECT", phone: phone, failsWith: .rejected)
            let first = try await pair("VERIFY", phone: phone)
            try store.add(first)
            try await attempt("VERIFY", phone: phone, failsWith: .conflict)
            let second = try await pair("REVIEW", phone: phone)
            try store.add(second)
            try await until {
                store.device(first.deviceId)?.snapshot?.snapshotVersion == 3
                    && store.device(second.deviceId)?.ready(at: .now) == true
            }
            XCTAssertEqual(store.pending(at: .now).count, 2)
            let firstState = try XCTUnwrap(store.device(first.deviceId))
            try await store.savePool(
                deviceId: first.deviceId, poolId: nil, name: "QA", members: ["a"], version: 3,
                generation: firstState.generation)
            XCTAssertEqual(store.device(first.deviceId)?.snapshot?.accounts.first?.poolId, "qa")
            XCTAssertEqual(store.device(second.deviceId)?.snapshot?.accounts.first?.poolId, "p")
            for key in store.pending(at: .now) {
                let state = try XCTUnwrap(store.device(key.deviceId))
                let prompt = try XCTUnwrap(state.snapshot?.session(key)?.pendingDecision)
                let ticket = try XCTUnwrap(state.ticket(for: key, prompt: prompt))
                try await store.submit(ticket, input: AnswerInput(action: .answer, answers: ["q1": "侧边栏"]))
            }
            try await until {
                store.device(first.deviceId)?.record.operations.first?.state == .observed
                    && store.device(second.deviceId)?.record.operations.first?.state == .unknown
                    && store.device(second.deviceId)?.ready(at: .now) == true
            }
            XCTAssertEqual(store.device(second.deviceId)?.generation, 2)
            XCTAssertEqual(store.device(second.deviceId)?.record.operations.count, 1)
            XCTAssertEqual(store.device(first.deviceId)?.snapshot?.instances.first?.sessions.first?.state, .running)
            XCTAssertEqual(store.pending(at: .now).map(\.deviceId), [second.deviceId])
            store.suspend()
            let reloaded = MobileStore()
            XCTAssertEqual(reloaded.devices.count, 2)
            XCTAssertTrue(reloaded.devices.allSatisfy { $0.link == .offline })
            XCTAssertEqual(reloaded.device(second.deviceId)?.record.operations.first?.state, .unknown)
            reloaded.resume()
            defer { reloaded.suspend() }
            try await until { reloaded.devices.allSatisfy { $0.ready(at: .now) } }
            let key = try XCTUnwrap(reloaded.pending(at: .now).first)
            let home = try XCTUnwrap(reloaded.device(key.deviceId))
            let prompt = try XCTUnwrap(home.snapshot?.session(key)?.pendingDecision)
            let ticket = try XCTUnwrap(home.ticket(for: key, prompt: prompt))
            XCTAssertEqual(home.blocked(ticket, now: .now), .conflict)
            for binding in [first, second] {
                let task = Task { await reloaded.revoke(binding.deviceId) }
                defer { task.cancel() }
                try await until { reloaded.device(binding.deviceId) == nil }
                XCTAssertThrowsError(try reloaded.add(binding))
            }
            XCTAssertTrue(MobileStore().devices.isEmpty)
        }
    }
#endif

#if LONGRUN_SERVER_TEST && targetEnvironment(simulator)
    import XCTest
    @testable import LongRun

    /// Opt-in test only. No production Keychain, cached user profiles or interactive Mac approvals.
    @MainActor final class ServerPairingTests: XCTestCase {
        func testPublicPairingReadReconnectAndRevoke() async throws {
            let path = try XCTUnwrap(ProcessInfo.processInfo.environment["LONGRUN_SERVER_TEST_PATH"])
            let work = URL(fileURLWithPath: path, isDirectory: true)
            let phone = PhoneIdentity()
            try phone.id.write(to: work.appending(path: "phone"), atomically: true, encoding: .utf8)
            let firstCode = try String(contentsOf: work.appending(path: "first"), encoding: .utf8)
            let first = try PairingExchange(reference: InviteReference(code: firstCode), phone: phone)
            defer { first.cancel() }
            let initial = try await first.lookup()
            XCTAssertTrue(initial.tenantId.hasPrefix("probe-"))
            do {
                _ = try await first.accept([.sessions, .accounts])
                XCTFail("The Mac declined this request")
            } catch ClientError.rejected {}
            first.cancel()
            let limit = Date().addingTimeInterval(12)
            while !FileManager.default.fileExists(atPath: work.appending(path: "invite").path), Date() < limit {
                try await Task.sleep(for: .milliseconds(100))
            }
            let code = try String(contentsOf: work.appending(path: "invite"), encoding: .utf8)
            let reference = try InviteReference(code: code)
            XCTAssertEqual(reference.relay, InviteReference.productionRelay)
            XCTAssertFalse(reference.allowsManagement)
            let exchange = try PairingExchange(reference: reference, phone: phone)
            defer { exchange.cancel() }
            let invite = try await exchange.lookup()
            XCTAssertTrue(invite.tenantId.hasPrefix("probe-"))
            XCTAssertEqual(invite.scopes, [.sessions, .accounts, .pools])
            let binding = try await exchange.accept([.sessions])
            XCTAssertEqual(binding.scopes, [.sessions])
            exchange.cancel()
            let replay = try PairingExchange(reference: reference, phone: phone)
            defer { replay.cancel() }
            do {
                _ = try await replay.lookup()
                XCTFail("A consumed QR code was accepted twice")
            } catch ClientError.expired {}
            var device = DeviceState(record: Checkpoint(binding: binding))
            for attempt in 1...2 {
                let channel = try DeviceChannel(binding, phone: phone)
                defer { channel.close() }
                let previous = device.record
                let capabilities = try await channel.authenticate(after: previous.generation)
                XCTAssertFalse(capabilities.contains("account.catalog.v1"))
                try device.authenticate(generation: channel.generation, capabilities: capabilities)
                try await channel.sync(prior: previous)
                let delivery = try await channel.receive(timeout: 12)
                try device.accept(delivery, now: .now)
                let snapshot = try XCTUnwrap(device.snapshot)
                XCTAssertTrue(device.ready(at: .now))
                XCTAssertEqual(snapshot.deviceId, binding.deviceId)
                XCTAssertGreaterThan(snapshot.snapshotVersion, previous.snapshot?.snapshotVersion ?? 0)
                XCTAssertEqual(snapshot.instances.first?.sessions.first?.title, "连通性验证")
                XCTAssertTrue(snapshot.accounts.isEmpty && snapshot.pools.isEmpty)
                if attempt == 2 {
                    try await channel.revoke()
                    let notice = try await channel.receive(timeout: 12)
                    XCTAssertThrowsError(try device.accept(notice, now: .now)) {
                        XCTAssertEqual($0 as? ClientError, .revoked)
                    }
                }
            }
        }
    }
#endif

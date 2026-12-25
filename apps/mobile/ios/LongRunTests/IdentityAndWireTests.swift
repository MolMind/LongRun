import CryptoKit
import Foundation
import Security
import XCTest
@testable import LongRun

final class IdentityAndWireTests: XCTestCase {
    private let relay = URL(string: "wss://relay.example.invalid/v1")!
    private func invitation(host: PhoneIdentity, now: Date = .now) -> Invitation {
        Invitation(
            inviteId: "R3L4Y7", tenantId: "test", deviceId: host.id, displayName: "测试 Mac",
            pairingVersion: 3, devicePublicKey: host.publicKey, agreementPublicKey: host.agreementPublicKey,
            relay: relay, scopes: [.sessions, .decisions], expiresAt: now.addingTimeInterval(120))
    }

    private func grant(_ invite: Invitation, request: PairingRequest, scopes: [Scope]) throws -> Bound {
        let fields = Grant(
            tenantId: invite.tenantId, pairingId: "p1", pairingVersion: 3, revocationVersion: 0,
            inviteId: invite.inviteId, deviceId: invite.deviceId, devicePublicKey: invite.devicePublicKey,
            agreementPublicKey: invite.agreementPublicKey, phoneDeviceId: request.phoneDeviceId,
            phonePublicKey: request.phonePublicKey, phoneAgreementPublicKey: request.phoneAgreementPublicKey,
            nonce: request.nonce, grantedScopes: scopes)
        return Bound(grant: fields, bindingHash: try Wire.encode(fields).digest)
    }

    func testScanChecksInvitationDigestAndExpiry() throws {
        let host = PhoneIdentity()
        let invite = invitation(host: host)
        let digest = try Wire.encode(invite).digest
        let url = "longrun://pair?relay=wss%3A%2F%2Frelay.example.invalid%2Fv1&invite=R3L4Y7&digest=" + digest
        let scanned = try InviteReference(code: url)
        XCTAssertEqual(scanned.relay, relay)
        try invite.validate(reference: scanned, now: .now)
        XCTAssertThrowsError(try invite.validate(reference: scanned, now: invite.expiresAt))
        XCTAssertThrowsError(try invitation(host: PhoneIdentity()).validate(reference: scanned, now: .now))
        XCTAssertThrowsError(try InviteReference(code: url + "&secret=abc"))
        XCTAssertThrowsError(try InviteReference(code: url + "&invite=other"))
    }

    func testRejectsNonTLSOrCredentialBearingAddresses() throws {
        for address in [
            "", "ws://localhost", "https://relay", "wss://me@relay", "wss://u:p@relay",
            "wss://relay?access_token=secret", "wss://relay#foo", "wss://relay:70000",
        ] {
            XCTAssertThrowsError(try InviteReference(code: "R3L4Y7", address: address))
        }
        XCTAssertThrowsError(try InviteReference(code: "123", address: relay.absoluteString))
        let valid = try InviteReference(code: " R3L4Y7 ", address: relay.absoluteString)
        XCTAssertFalse(valid.allowsManagement)
    }

    func testBoundChecksNonceRecipientAndScopeEscalation() throws {
        let host = PhoneIdentity()
        let phone = PhoneIdentity()
        let invite = invitation(host: host)
        func request(nonce: String) -> PairingRequest {
            PairingRequest(
                inviteId: invite.inviteId, phoneDeviceId: phone.id, phonePublicKey: phone.publicKey,
                phoneAgreementPublicKey: phone.agreementPublicKey, displayName: "iPhone", nonce: nonce,
                requestedScopes: [.sessions])
        }
        let accept = request(nonce: try Wire.nonce())
        let bound = try grant(invite, request: accept, scopes: [.sessions])
        let valid = try bound.verified(for: invite, request: accept, now: .now)
        XCTAssertEqual(valid.deviceId, host.id)
        XCTAssertEqual(valid.phoneDeviceId, phone.id)
        XCTAssertThrowsError(try bound.verified(for: invite, request: request(nonce: Wire.nonce()), now: .now))
        XCTAssertThrowsError(try bound.verified(for: invite, request: accept, now: invite.expiresAt))
        let tampered = Bound(grant: bound.grant, bindingHash: "other")
        XCTAssertThrowsError(try tampered.verified(for: invite, request: accept, now: .now))
        let escalated = try grant(invite, request: accept, scopes: [.sessions, .decisions])
        XCTAssertThrowsError(try escalated.verified(for: invite, request: accept, now: .now))
    }

    @MainActor
    func testEnvelopeGuardsSignatureScopeTargetGenerationAndExpiry() throws {
        let host = PhoneIdentity()
        let phone = PhoneIdentity()
        let invite = invitation(host: host)
        let accept = PairingRequest(
            inviteId: invite.inviteId, phoneDeviceId: phone.id, phonePublicKey: phone.publicKey,
            phoneAgreementPublicKey: phone.agreementPublicKey, displayName: "iPhone",
            nonce: try Wire.nonce(), requestedScopes: [.sessions])
        let bound = try grant(invite, request: accept, scopes: [.sessions])
        let binding = try bound.verified(for: invite, request: accept, now: .now)
        func frame(to target: String) -> Frame<HostStatus> {
            Frame(
                type: "host.status", tenantId: binding.tenantId, sourceDeviceId: host.id, targetDeviceId: target,
                pairingId: binding.id, pairingVersion: binding.pairingVersion, revocationVersion: 0,
                scopeDigest: binding.scopeDigest, connectionGeneration: 2, sequence: 11,
                payload: HostStatus(online: true, snapshotVersion: 3))
        }
        let good = try frame(to: phone.id).signed(by: host.signingKey)
        let delivery = try DeviceChannel.decode(good, binding: binding, generation: 2, now: .now)
        XCTAssertEqual(delivery.sequence, 11)
        var wrongScope = frame(to: phone.id)
        wrongScope.scopeDigest = "bad"
        var wrongVersion = frame(to: phone.id)
        wrongVersion.revocationVersion = 4
        for bytes in try [
            frame(to: "phone2").signed(by: host.signingKey), frame(to: phone.id).signed(by: phone.signingKey),
            wrongScope.signed(by: host.signingKey), wrongVersion.signed(by: host.signingKey),
        ] {
            XCTAssertThrowsError(try DeviceChannel.decode(bytes, binding: binding, generation: 2, now: .now))
        }
        XCTAssertThrowsError(try DeviceChannel.decode(good, binding: binding, generation: 3, now: .now))
        XCTAssertThrowsError(
            try DeviceChannel.decode(good, binding: binding, generation: 2, now: .now.addingTimeInterval(61)))
    }

    @MainActor func testRelayAcknowledgesOnlyALocalRevocationOnItsOwnChannel() throws {
        let binding = Demo.fixtures()[0].binding
        let value = binding.revocationVersion + 1
        let notice = Revocation(pairingId: binding.id, revocationVersion: value, effectiveAt: .now, reason: "revoked")
        var frame = Frame(
            type: "pairing.revoked", tenantId: binding.tenantId, sourceDeviceId: "relay",
            targetDeviceId: binding.phoneDeviceId, pairingId: binding.id, pairingVersion: binding.pairingVersion,
            revocationVersion: value, scopeDigest: binding.scopeDigest, connectionGeneration: 4, sequence: 1,
            payload: notice)
        func decode(_ pending: Bool, generation: Int = 4) throws -> Delivery {
            try DeviceChannel.decode(
                Wire.encode(frame), binding: binding, generation: generation,
                now: .now, awaitingRevocation: pending)
        }
        XCTAssertThrowsError(try decode(false))
        XCTAssertThrowsError(try decode(true, generation: 5))
        if case .revoked(let result) = try decode(true).message {
            XCTAssertEqual(result.revocationVersion, value)
        } else {
            XCTFail("Expected revocation acknowledgement")
        }
        frame.pairingId = "another"
        XCTAssertThrowsError(try decode(true))
    }

    func testStrictCatalogAndWireDecoding() throws {
        let original = Demo.fixtures()[0].snapshot!
        let bytes = try Wire.encode(original)
        let restored = try Wire.decode(DeviceSnapshot.self, from: bytes)
        XCTAssertEqual(restored.accounts, original.accounts)
        let string = String(decoding: bytes, as: UTF8.self)
        let extraField = string.replacingOccurrences(of: "\"planType\"", with: "\"cookie\":\"bad\",\"planType\"")
        XCTAssertThrowsError(try Wire.decode(DeviceSnapshot.self, from: Data(extraField.utf8)))
        let duplicate = string.replacingOccurrences(of: "\"quota\":", with: "\"quota\":9,\"quota\":")
        XCTAssertThrowsError(try Wire.decode(DeviceSnapshot.self, from: Data(duplicate.utf8)))
        XCTAssertThrowsError(try Wire.type(of: Data(count: Wire.maxBytes + 1)))
        XCTAssertNotEqual(try Wire.nonce(), try Wire.nonce())
    }

    func testKeychainAndEncryptedOfflineCheckpoint() throws {
        let service = "com.molmind.LongRun.ios.tests." + UUID().uuidString
        defer { SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: service] as CFDictionary) }
        let phone = try PhoneIdentity.load(service: service)
        let reloaded = try PhoneIdentity.load(service: service)
        XCTAssertEqual(reloaded.id, phone.id)
        XCTAssertEqual(reloaded.publicKey, phone.publicKey)
        XCTAssertEqual(reloaded.agreementPublicKey, phone.agreementPublicKey)
        XCTAssertNotEqual(phone.publicKey, phone.agreementPublicKey)
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let vault = LocalVault(phone: phone, file: url)
        let other = PhoneIdentity()
        let binding = DeviceBinding(
            tenantId: "t", pairingId: "p", pairingVersion: 1, revocationVersion: 1,
            deviceId: "macbook", phoneDeviceId: phone.id, displayName: "macbook",
            relay: relay, devicePublicKey: other.publicKey,
            agreementPublicKey: other.agreementPublicKey, scopes: Scope.allCases)
        let record = Checkpoint(binding: binding, snapshot: Demo.fixtures()[0].snapshot, generation: 7, sequence: 15)
        try vault.write(.init(records: [record]))
        let bytes = try Data(contentsOf: url)
        XCTAssertNil(bytes.range(of: Data("Landing page QA".utf8)))
        let restored = try LocalVault(phone: reloaded, file: url).read()
        XCTAssertEqual(restored.records, [record])
        XCTAssertEqual(DeviceState(record: restored.records[0]).link, .offline)
        XCTAssertThrowsError(try LocalVault(phone: PhoneIdentity(), file: url).read())
        try bytes.dropLast().write(to: url)
        XCTAssertThrowsError(try vault.read())
    }
}

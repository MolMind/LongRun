import CryptoKit
import Foundation

struct InviteReference: Equatable {
    let relay: URL
    let inviteId: String
    let digest: String?
    let scanKey: String?

    static let productionRelay: URL? = {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "LongRunRelayURL") as? String,
              let url = URL(string: value), validRelay(url) else { return nil }
        return url
    }()

    static func validRelay(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let host = parts.host, !host.isEmpty, parts.scheme == "wss",
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
            parts.port.map({ (1...65535).contains($0) }) ?? true, url.absoluteString.utf8.count <= 1024
        else { return false }
        return true
    }

    init(code: String, address: String = "") throws {
        let text = code.trimmed
        guard text.utf8.count <= 2048 else { throw ClientError.invalidInvite }
        var relayString = address.trimmed
        var reference = text
        if text.hasPrefix("longrun://") {
            guard let parts = URLComponents(string: text), parts.host == "pair", parts.path.isEmpty,
                parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
                let items = parts.queryItems, [3, 4].contains(items.count),
                Set(items.map(\.name)).count == items.count,
                items.allSatisfy({ ["relay", "invite", "digest", "key"].contains($0.name) && $0.value != nil }),
                let url = items.first(where: { $0.name == "relay" })?.value,
                let id = items.first(where: { $0.name == "invite" })?.value,
                let hash = items.first(where: { $0.name == "digest" })?.value,
                (try? Data(base64URL: hash).count) == 32
            else { throw ClientError.invalidInvite }
            relayString = url
            reference = id
            digest = hash
            scanKey = items.first(where: { $0.name == "key" })?.value
            if let scanKey, (try? PhoneLink.decode(scanKey).count) != 32 { throw ClientError.invalidInvite }
        } else {
            digest = nil
            scanKey = nil
        }
        guard let relay = URL(string: relayString, encodingInvalidCharacters: false), Self.validRelay(relay),
            reference.isWireID, reference.utf8.count >= 6
        else { throw ClientError.invalidInvite }
        self.relay = relay
        inviteId = reference
    }

    var allowsManagement: Bool { (relay == Self.productionRelay && scanKey != nil) || Self.testHost(relay) }

    static func testHost(_ relay: URL) -> Bool {
        #if DEBUG && targetEnvironment(simulator)
            ["localhost", "127.0.0.1"].contains(relay.host())
        #else
            false
        #endif
    }
}

struct InviteLookup: Codable {
    let inviteId: String
}

struct Invitation: Codable, Equatable {
    let inviteId: String
    let tenantId: String
    let deviceId: String
    let displayName: String
    let pairingVersion: Int
    let devicePublicKey: String
    let agreementPublicKey: String
    let relay: URL
    let scopes: [Scope]
    let expiresAt: Date
    var hostInfo: LinkDevice?
    var scanRequired: Bool?

    func validate(reference: InviteReference, now: Date) throws {
        guard reference.inviteId == inviteId, relay == reference.relay,
            deviceId.isWireID, tenantId.isWireID, displayName.isLabel, pairingVersion > 0,
            Scope.valid(scopes), (scanRequired == true) == (reference.scanKey != nil),
            scanRequired != true || (hostInfo?.valid == true && reference.allowsManagement
                && Set(scopes.map(\.rawValue)) == Set(PhoneLink.scopes)), devicePublicKey != agreementPublicKey,
            (try? Curve25519.Signing.PublicKey(rawRepresentation: Data(base64URL: devicePublicKey))) != nil,
            (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(base64URL: agreementPublicKey))) != nil
        else { throw ClientError.invalidInvite }
        guard expiresAt > now, expiresAt <= now.addingTimeInterval(330) else { throw ClientError.expired }
        if let digest = reference.digest {
            guard try Wire.encode(self).digest == digest else { throw ClientError.invalidInvite }
        }
    }
}

struct PairingRequest: Codable {
    let inviteId: String
    let phoneDeviceId: String
    let phonePublicKey: String
    let phoneAgreementPublicKey: String
    let displayName: String
    let nonce: String
    let requestedScopes: [Scope]
    var phoneInfo: LinkDevice?
    var scanProof: String?
}

struct Grant: Codable {
    let tenantId: String
    let pairingId: String
    let pairingVersion: Int
    let revocationVersion: Int
    let inviteId: String
    let deviceId: String
    let devicePublicKey: String
    let agreementPublicKey: String
    let phoneDeviceId: String
    let phonePublicKey: String
    let phoneAgreementPublicKey: String
    let nonce: String
    let grantedScopes: [Scope]
}

struct Bound: Codable {
    let grant: Grant
    let bindingHash: String

    func verified(for invitation: Invitation, request: PairingRequest, now: Date) throws -> DeviceBinding {
        guard now < invitation.expiresAt else { throw ClientError.expired }
        guard try Wire.encode(grant).digest == bindingHash, grant.tenantId == invitation.tenantId,
            grant.pairingId.isWireID, grant.pairingVersion == invitation.pairingVersion, grant.revocationVersion >= 0,
            grant.inviteId == invitation.inviteId, grant.inviteId == request.inviteId,
            grant.deviceId == invitation.deviceId, grant.devicePublicKey == invitation.devicePublicKey,
            grant.agreementPublicKey == invitation.agreementPublicKey,
            grant.phoneDeviceId == request.phoneDeviceId, grant.phonePublicKey == request.phonePublicKey,
            grant.phoneAgreementPublicKey == request.phoneAgreementPublicKey, grant.nonce == request.nonce,
            invitation.scanRequired != true || (request.scanProof != nil && Set(grant.grantedScopes) == Set(invitation.scopes)),
            Scope.valid(grant.grantedScopes), Set(grant.grantedScopes).isSubset(of: request.requestedScopes),
            Set(request.requestedScopes).isSubset(of: invitation.scopes)
        else { throw ClientError.rejected }
        return DeviceBinding(
            tenantId: grant.tenantId, pairingId: grant.pairingId, pairingVersion: grant.pairingVersion,
            revocationVersion: grant.revocationVersion, deviceId: grant.deviceId,
            phoneDeviceId: grant.phoneDeviceId, displayName: invitation.displayName,
            relay: invitation.relay, devicePublicKey: grant.devicePublicKey,
            agreementPublicKey: grant.agreementPublicKey, scopes: grant.grantedScopes,
            hostInfo: invitation.hostInfo, sealed: invitation.scanRequired)
    }
}

@MainActor
final class PairingExchange {
    let reference: InviteReference
    private let phone: PhoneIdentity
    private let socket: RelaySocket
    private var offered: Invitation?

    init(reference: InviteReference, phone: PhoneIdentity) throws {
        self.reference = reference
        self.phone = phone
        socket = try RelaySocket(url: reference.relay)
    }

    func lookup() async throws -> Invitation {
        // A lookup discloses neither a stable phone ID nor a phone public key.
        let lookup = Frame(
            type: "pairing.invite.lookup", tenantId: "unbound",
            sourceDeviceId: UUID().uuidString, targetDeviceId: "relay",
            payload: InviteLookup(inviteId: reference.inviteId))
        try await socket.send(Wire.encode(lookup))
        let bytes = try await socket.receive(timeout: 12)
        try checkFailure(bytes, recipient: lookup.sourceDeviceId)
        let frame = try Wire.decode(Frame<Invitation>.self, from: bytes)
        try frame.validate(type: "pairing.invite.created", recipient: lookup.sourceDeviceId, now: .now)
        let invitation = frame.payload
        try invitation.validate(reference: reference, now: .now)
        try frame.verifySignature(key: invitation.devicePublicKey)
        guard frame.sourceDeviceId == invitation.deviceId, frame.tenantId == invitation.tenantId
        else { throw ClientError.invalidInvite }
        offered = invitation
        return invitation
    }

    func accept(_ scopes: Set<Scope>) async throws -> DeviceBinding {
        guard let invitation = offered else { throw ClientError.invalidInvite }
        offered = nil
        try invitation.validate(reference: reference, now: .now)
        let allowed = invitation.scopes.filter { scope in
            reference.allowsManagement || ![.decisions, .controls, .editPools, .editAccounts].contains(scope)
        }
        guard scopes.isSubset(of: allowed), Scope.valid(Array(scopes)) else { throw ClientError.restricted }
        var request = PairingRequest(
            inviteId: invitation.inviteId, phoneDeviceId: phone.id, phonePublicKey: phone.publicKey,
            phoneAgreementPublicKey: phone.agreementPublicKey, displayName: invitation.scanRequired == true ? phone.deviceInfo.name : "iPhone", nonce: try Wire.nonce(),
            requestedScopes: Scope.allCases.filter(scopes.contains))
        if let key = reference.scanKey {
            guard scopes == Set(invitation.scopes) else { throw ClientError.restricted }
            request.phoneInfo = phone.deviceInfo
            request.scanProof = try PhoneLink.proof(key: key, request: PhoneLink.dictionary(Wire.encode(request)))
        }
        let accept = Frame(
            type: "pairing.invite.accept", tenantId: invitation.tenantId, sourceDeviceId: phone.id,
            targetDeviceId: invitation.deviceId, pairingVersion: invitation.pairingVersion, payload: request)
        try await socket.send(accept.signed(by: phone.signingKey))
        let bytes = try await socket.receive(timeout: max(1, invitation.expiresAt.timeIntervalSinceNow))
        try checkFailure(bytes, recipient: phone.id)
        let frame = try Wire.decode(Frame<Bound>.self, from: bytes)
        try frame.validate(type: "pairing.bound", recipient: phone.id, now: .now)
        try frame.verifySignature(key: invitation.devicePublicKey)
        let binding = try frame.payload.verified(for: invitation, request: request, now: .now)
        try frame.validateRoute(binding, from: binding.deviceId)
        return binding
    }

    private func checkFailure(_ bytes: Data, recipient: String) throws {
        guard try Wire.type(of: bytes) == "error" else { return }
        let frame = try Wire.decode(Frame<RelayFailure>.self, from: bytes)
        try frame.validate(type: "error", recipient: recipient, now: .now)
        throw frame.payload.error
    }

    func cancel() { socket.close() }
}

import Foundation

enum HostMessage {
    case snapshot(DeviceSnapshot)
    case event(SessionEvent)
    case receipt(Receipt)
    case catalog(CatalogReceipt)
    case status(HostStatus)
    case resync
    case revoked(Revocation)
    case failure(RelayFailure)
}

struct Delivery {
    let sequence: Int
    let validUntil: Date
    let message: HostMessage
}

@MainActor
final class DeviceChannel {
    let binding: DeviceBinding
    private let socket: RelaySocket
    private let phone: PhoneIdentity
    private var sent = 0
    private var awaitingRevocation = false
    private(set) var generation = 0

    init(_ binding: DeviceBinding, phone: PhoneIdentity) throws {
        guard phone.id == binding.phoneDeviceId else { throw ClientError.revoked }
        self.phone = phone
        self.binding = binding
        socket = try RelaySocket(url: binding.relay)
    }

    func authenticate(after previous: Int) async throws -> [String] {
        let clientNonce = try Wire.nonce()
        let hello = Hello(
            deviceId: phone.id, publicKey: phone.publicKey,
            publicKeyFingerprint: try Data(base64URL: phone.publicKey).digest,
            lastRevocationVersion: binding.revocationVersion,
            capabilities: binding.advertisedCapabilities, clientNonce: clientNonce)
        try await send("device.hello", hello, to: "relay")
        let challenge: Frame<Challenge> = try await handshake(type: "device.challenge")
        guard challenge.payload.clientNonce == clientNonce, challenge.payload.algorithm == "Ed25519",
            challenge.connectionGeneration > previous,
            try Data(base64URL: challenge.payload.nonce).count == 32
        else { throw ClientError.invalidFrame }
        generation = challenge.connectionGeneration
        let proof = Proof(nonce: challenge.payload.nonce, clientNonce: clientNonce)
        try await send("device.proof", proof, to: "relay")
        let accepted: Frame<Accepted> = try await handshake(type: "device.accepted")
        guard accepted.payload.nonce == proof.nonce, accepted.connectionGeneration == generation
        else { throw ClientError.invalidFrame }
        return hello.capabilities.filter(accepted.payload.capabilities.contains)
    }

    private func handshake<T: Codable>(type: String) async throws -> Frame<T> {
        let data = try await socket.receive(timeout: 12)
        if try Wire.type(of: data) == "error" {
            let frame = try Wire.decode(Frame<RelayFailure>.self, from: data)
            try frame.validate(type: "error", recipient: phone.id, now: .now)
            if binding.sealed == true, binding.management, frame.payload.error == .revoked,
                frame.sourceDeviceId == "relay", frame.tenantId == binding.tenantId,
                frame.pairingId == binding.id, frame.pairingVersion == binding.pairingVersion,
                frame.scopeDigest == binding.scopeDigest, (frame.revocationVersion ?? -1) > binding.revocationVersion {
                throw ClientError.revoked
            }
            try frame.validateRoute(binding, from: "relay")
            throw frame.payload.error
        }
        let frame = try Wire.decode(Frame<T>.self, from: data)
        try frame.validate(type: type, recipient: phone.id, now: .now)
        try frame.validateRoute(binding, from: "relay")
        return frame
    }

    func sync(prior: Checkpoint) async throws {
        let request = SyncRequest(
            deviceId: binding.deviceId, lastSnapshotVersion: prior.snapshot?.snapshotVersion ?? 0,
            lastSequence: prior.sequence, lastConnectionGeneration: prior.generation, full: true,
            phoneInfo: binding.sealed == true ? phone.deviceInfo : nil, accountCards: binding.sealed == true ? true : nil,
            mainSwitch: binding.sealed == true && binding.scopes.contains(.controls) ? true : nil)
        try await send("sync.request", request)
    }

    func submit(_ command: Submission) async throws {
        guard binding.management else { throw ClientError.restricted }
        guard command.sourceDeviceId == phone.id, command.targetDeviceId == binding.deviceId,
            command.pairingId == binding.id, generation == command.clientConnectionGeneration,
            command.pairingVersion == binding.pairingVersion, command.revocationVersion == binding.revocationVersion
        else { throw ClientError.stale }
        try await send("decision.submit", command)
    }

    func update(_ command: PoolEdit) async throws {
        guard binding.management else { throw ClientError.restricted }
        guard command.deviceId == binding.deviceId, command.pairingId == binding.id else { throw ClientError.stale }
        try await send("pool.update", command)
    }

    func update(_ command: AccountEdit) async throws {
        guard binding.management, binding.scopes.contains(.editAccounts) else { throw ClientError.restricted }
        guard command.deviceId == binding.deviceId, command.pairingId == binding.id else { throw ClientError.stale }
        if command.action == .switchMain {
            guard binding.scopes.contains(.controls), binding.scopes.contains(.pools) else { throw ClientError.restricted }
        }
        try await send("catalog.update", command)
    }

    func revoke() async throws {
        awaitingRevocation = true
        do {
            try await send("pairing.revoke", RevokeRequest(pairingId: binding.id), to: "relay")
        } catch {
            awaitingRevocation = false
            throw error
        }
    }

    private func send<T: Codable>(_ type: String, _ body: T, to target: String? = nil) async throws {
        sent += 1
        let frame = Frame(
            type: type, tenantId: binding.tenantId, sourceDeviceId: phone.id,
            targetDeviceId: target ?? binding.deviceId, pairingId: binding.id,
            pairingVersion: binding.pairingVersion, revocationVersion: binding.revocationVersion,
            scopeDigest: binding.scopeDigest, connectionGeneration: generation, sequence: sent,
            payload: body)
        var bytes = try frame.signed(by: phone.signingKey)
        if binding.sealed == true, target == nil {
            bytes = try PhoneLink.seal(bytes, local: phone.agreementKey, peer: binding.agreementPublicKey, signer: phone.signingKey)
        }
        guard bytes.count <= Wire.maxBytes else { throw ClientError.invalidFrame }
        try await socket.send(bytes)
    }

    func receive(timeout: TimeInterval) async throws -> Delivery {
        var data = try await socket.receive(timeout: timeout)
        if binding.sealed == true, try !["pairing.revoked", "error"].contains(Wire.type(of: data)) {
            data = try PhoneLink.open(data, local: phone.agreementKey, peer: binding.agreementPublicKey,
                                      signingPublicKey: binding.devicePublicKey)
        }
        let delivery = try Self.decode(
            data, binding: binding, generation: generation, now: .now, awaitingRevocation: awaitingRevocation)
        if case .revoked = delivery.message { awaitingRevocation = false }
        return delivery
    }

    /// Only the pinned source Mac may sign session facts or an observed receipt.
    static func decode(
        _ bytes: Data, binding: DeviceBinding, generation: Int, now: Date, awaitingRevocation: Bool = false
    ) throws -> Delivery {
        let type = try Wire.type(of: bytes)
        func decode<T: Codable>(_ wrap: (T) -> HostMessage) throws -> Delivery {
            let frame = try Wire.decode(Frame<T>.self, from: bytes)
            try frame.validate(type: type, recipient: binding.phoneDeviceId, now: now)
            try frame.validateRoute(binding, from: binding.deviceId)
            try frame.verifySignature(key: binding.devicePublicKey)
            guard frame.connectionGeneration == generation, frame.sequence > 0 else { throw ClientError.stale }
            return Delivery(sequence: frame.sequence, validUntil: frame.expiresAt, message: wrap(frame.payload))
        }

        switch type {
        case "session.snapshot": return try decode(HostMessage.snapshot)
        case "session.event": return try decode(HostMessage.event)
        case "decision.receipt": return try decode(HostMessage.receipt)
        case "catalog.receipt": return try decode(HostMessage.catalog)
        case "host.status": return try decode(HostMessage.status)
        case "pairing.revoked":
            // A server notice can only retire this exact grant on the production TLS connection.
            if awaitingRevocation || (binding.sealed == true && binding.management) {
                let frame = try Wire.decode(Frame<Revocation>.self, from: bytes)
                if frame.sourceDeviceId == "relay" {
                    try frame.validate(type: type, recipient: binding.phoneDeviceId, now: now)
                    let notice = frame.payload
                    guard frame.signature == nil, frame.tenantId == binding.tenantId, frame.pairingId == binding.id,
                        frame.pairingVersion == binding.pairingVersion, frame.scopeDigest == binding.scopeDigest,
                        frame.connectionGeneration == generation, frame.sequence > 0, notice.pairingId == binding.id,
                        frame.revocationVersion == notice.revocationVersion,
                        notice.revocationVersion > binding.revocationVersion,
                        notice.effectiveAt <= now.addingTimeInterval(30)
                    else { throw ClientError.invalidFrame }
                    return Delivery(sequence: frame.sequence, validUntil: frame.expiresAt, message: .revoked(notice))
                }
            }
            return try decode(HostMessage.revoked)
        case "sync.resyncRequired": return try decode { (_: ResyncRequest) in .resync }
        case "error": return try decode(HostMessage.failure)
        default: throw ClientError.invalidFrame
        }
    }

    func close() { socket.close() }
}

extension DeviceState {
    mutating func accept(_ delivery: Delivery, now: Date) throws {
        let sequence = delivery.sequence
        let deadline = delivery.validUntil
        guard deadline > now else { throw ClientError.stale }
        if case .revoked(let notice) = delivery.message {
            guard notice.pairingId == binding.id, notice.revocationVersion > binding.revocationVersion,
                notice.effectiveAt <= now.addingTimeInterval(30)
            else { throw ClientError.invalidFrame }
            throw ClientError.revoked
        }
        if link == .revoking { return }
        if sequence <= record.sequence { return }
        if case .snapshot(let snapshot) = delivery.message {
            try replace(snapshot, sequence: sequence, validUntil: deadline, now: now)
            return
        }
        if link == .resyncRequired { return }
        guard ready(at: now), sequence == record.sequence + 1 else { throw ClientError.stale }
        switch delivery.message {
        case .snapshot, .revoked: throw ClientError.invalidFrame
        case .event(let event): try apply(event, sequence: sequence, validUntil: deadline, now: now)
        case .receipt(let receipt): try receive(receipt, sequence: sequence, validUntil: deadline, now: now)
        case .catalog(let receipt):
            guard receipt.error.isLabel, receipt.operationId.isWireID,
                pendingAccount?.operationId == receipt.operationId || pendingPool?.operationId == receipt.operationId
            else { throw ClientError.stale }
            catalogFailure = receipt
            pendingAccount = nil
            pendingPool = nil
            record.sequence = sequence
            freshUntil = deadline
        case .resync: throw ClientError.stale
        case .failure(let problem): throw problem.error
        case .status(let status):
            guard status.online else { throw ClientError.offline }
            guard status.snapshotVersion == snapshot?.snapshotVersion else { throw ClientError.stale }
            record.sequence = sequence
            freshUntil = deadline
        }
    }
}

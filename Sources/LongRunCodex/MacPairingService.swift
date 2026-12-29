import CryptoKit
import Foundation
import LongRunCore
import Security

/// Settings supplied by the deployment environment. The bootstrap token is
/// read once by the host process and is never written to LongRun state files.
package struct RelayConfiguration: Sendable, Equatable {
    package let relay: URL
    package let api: URL
    package let tenantID: String
    package let bootstrapToken: String

    package init(relay: URL, api: URL, tenantID: String, bootstrapToken: String) throws {
        func valid(_ url: URL, scheme: String) -> Bool {
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
                parts.query == nil, parts.fragment == nil else { return false }
            return parts.scheme == scheme || (parts.scheme == String(scheme.dropLast()) && ["localhost", "127.0.0.1"].contains(host))
        }
        guard valid(relay, scheme: "wss"), valid(api, scheme: "https"), !tenantID.isEmpty, !bootstrapToken.isEmpty
        else { throw CodexIssue.relay("请检查服务地址和注册配置。") }
        self.relay = relay; self.api = api; self.tenantID = tenantID; self.bootstrapToken = bootstrapToken
    }

    package static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Self?
    {
        guard let relayText = environment["LONGRUN_RELAY_URL"], let relay = URL(string: relayText),
            let tenant = environment["LONGRUN_RELAY_TENANT"], let token = environment["LONGRUN_RELAY_TOKEN"]
        else { return nil }
        let api: URL
        if let apiText = environment["LONGRUN_RELAY_API_URL"], let value = URL(string: apiText) {
            api = value
        } else {
            guard var components = URLComponents(url: relay, resolvingAgainstBaseURL: false) else { return nil }
            components.scheme = relay.scheme == "wss" ? "https" : "http"
            let path = components.path
            if path.hasSuffix("/v1/ws") {
                components.path = String(path.dropLast("/v1/ws".count))
            } else {
                components.path = ""
            }
            guard let value = components.url else { return nil }
            api = value
        }
        return try? Self(relay: relay, api: api, tenantID: tenant, bootstrapToken: token)
    }

    package static var savedBootstrapToken: String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.molmind.LongRun.relay.v1",
            kSecAttrAccount as String: "bootstrap",
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
            let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    package static func saveBootstrapToken(_ token: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.molmind.LongRun.relay.v1",
            kSecAttrAccount as String: "bootstrap",
        ]
        let data = Data(token.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            _ = SecItemAdd(item as CFDictionary, nil)
        }
    }

    // Legacy Keychain entries have no host binding. Only builds explicitly
    // configured for that deployment may retrieve the old bootstrap token.
    package static func hosted() -> Self? {
        guard let base = Bundle.main.object(forInfoDictionaryKey: "LongRunServiceBaseURL") as? String,
            let tenant = Bundle.main.object(forInfoDictionaryKey: "LongRunLegacyRelayTenant") as? String,
            let api = URL(string: base), api.scheme == "https",
            var components = URLComponents(url: api.appending(path: "v1/ws"), resolvingAgainstBaseURL: false)
        else { return nil }
        components.scheme = "wss"
        guard let relay = components.url, let token = savedBootstrapToken else { return nil }
        return try? Self(relay: relay, api: api, tenantID: tenant, bootstrapToken: token)
    }
}

private final class RelayNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

package struct PairInvitation: Codable, Equatable, Sendable {
    package let inviteId: String
    package let tenantId: String
    package let deviceId: String
    package let displayName: String
    package let pairingVersion: Int
    package let devicePublicKey: String
    package let agreementPublicKey: String
    package let relay: URL
    package let scopes: [String]
    package let expiresAt: Date
    package var hostInfo: LinkDevice?
    package var scanRequired: Bool?
}

package struct PendingPairing: Sendable, Equatable {
    let nonce: String
    package let inviteId: String
    package let phoneDeviceId: String
    package let requestedScopes: [String]
    package let verifiedScan: Bool
    package let displayName: String
}

/// Mac-side control connection for the formal Relay. It owns only the
/// LongRun-isolated host identity. A caller provides the actual session
/// projection through `observeFrame`, keeping daily Codex windows untouched.
@MainActor package final class MacPairingService {
    package let configuration: RelayConfiguration
    package let identity: HostRelayIdentity
    package var observeFrame: ((Data) -> Void)?
    package var observePairing: ((PendingPairing) -> Void)?
    /// The app supplies a bounded projection for a verified phone request.
    /// The callback runs on the Mac actor and never receives the daily Codex
    /// window unless the caller has already selected an isolated target.
    package var provideSync: (@MainActor ([String: Any]) -> [String: Any]?)?
    package var handleAction: (@MainActor (PhoneRequest) -> Void)?
    package var devicesChanged: (@MainActor () -> Void)?
    private var scanKey: String?
    private var incomingSequences: [String: (generation: Int, sequence: Int)] = [:]
    private var lastVersions: [String: Int] = [:]
    package var hasManagementSubscriber: Bool {
        syncRoutes.keys.contains { grants[$0]?.manages == true && grants[$0]?.scopes.contains("session.control") == true }
    }
    package var phones: [PairedPhone] {
        grants.values.map {
            PairedPhone(id: $0.route.id, phoneID: $0.phoneID,
                device: $0.device ?? LinkDevice(name: "iPhone", model: "iPhone", system: "iOS"),
                connected: syncRoutes[$0.route.id] != nil && isConnected, pendingRemoval: $0.revoking == true,
                lastConnected: $0.lastConnected, managed: $0.manages)
        }.sorted { ($0.lastConnected ?? .distantPast) > ($1.lastConnected ?? .distantPast) }
    }

    private let session: URLSession
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pendingInvitations: [String: PairInvitation] = [:]
    private var pendingRequests: [String: (PendingPairing, [String: Any])] = [:]
    private var grants: [String: RelayGrant] = [:]
    private var grantsFile: URL?
    private var starting: Task<Void, Error>?
    package var hasGrants: Bool { !grants.isEmpty }
    package var hasSubscribers: Bool { !syncRoutes.isEmpty }
    package var isConnected: Bool { connected && socket?.state == .running }
    private var sentSequence = 0
    private var generation = 0
    private var outboundSequences: [String: Int] = [:]
    private var syncRoutes: [String: (target: String, route: PairingRoute, generation: Int, cards: Bool, mainSwitch: Bool)] = [:]
    private var connected = false

    package init(configuration: RelayConfiguration, identity: HostRelayIdentity) {
        self.configuration = configuration
        self.identity = identity
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.httpCookieStorage = nil; config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]; config.timeoutIntervalForRequest = 15
        session = URLSession(configuration: config, delegate: RelayNoRedirect(), delegateQueue: nil)
    }

    package func restoreGrants(from file: URL) throws {
        let saved = try PrivateFiles.read([String: RelayGrant].self, from: file) ?? [:]
        grants = saved.filter {
            $0.key == $0.value.route.id && $0.value.matches(configuration, host: identity.deviceId)
        }
        grantsFile = file
    }

    private func saveGrants() throws {
        if let grantsFile { try PrivateFiles.store(grants, at: grantsFile) }
    }

    package func register() async throws {
        _ = try await post(
            path: "/v1/hosts/register",
            body: [
                "tenantId": configuration.tenantID, "deviceId": identity.deviceId,
                "displayName": HostRelayIdentity.displayName, "publicKey": identity.publicKey,
                "agreementPublicKey": identity.agreementPublicKey,
            ])
    }

    package func createScanInvitation() async throws -> PairInvitation {
        try await createInvitation(scopes: PhoneLink.scopes, automatic: true)
    }

    package func createInvitation(scopes: [String] = ["session.read", "account.catalog", "pool.read"], automatic: Bool = false) async throws
        -> PairInvitation
    {
        guard isConnected else { throw CodexIssue.relay("Mac 尚未连接，请重试。") }
        let raw = try await post(
            path: "/v1/invites",
            body: [
                "tenantId": configuration.tenantID, "deviceId": identity.deviceId,
                "publicKey": identity.publicKey, "scopes": scopes,
            ])
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let data = try JSONSerialization.data(withJSONObject: raw)
        guard var invitation = try? decoder.decode(PairInvitation.self, from: data) else {
            throw CodexIssue.relay("邀请缺少设备信息或到期时间格式有误。")
        }
        guard invitation.relay == configuration.relay, invitation.tenantId == configuration.tenantID,
            invitation.deviceId == identity.deviceId, invitation.devicePublicKey == identity.publicKey,
            invitation.agreementPublicKey == identity.agreementPublicKey, invitation.pairingVersion > 0,
            invitation.scopes == scopes, invitation.expiresAt > Date(), invitation.expiresAt.timeIntervalSinceNow <= 330
        else { throw CodexIssue.relay("邀请与本机、服务地址或有效期不符。") }
        if automatic {
            invitation.hostInfo = HostRelayIdentity.computer
            invitation.scanRequired = true
        }
        scanKey = automatic ? PhoneLink.newScanKey() : nil
        pendingRequests.removeAll()
        pendingInvitations = [invitation.inviteId: invitation]
        return invitation
    }

    package func code(for invitation: PairInvitation) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes];
        encoder.dateEncodingStrategy = .iso8601
        let digest = Data(SHA256.hash(data: try encoder.encode(invitation))).base64URL
        var components = URLComponents(); components.scheme = "longrun"; components.host = "pair"
        components.queryItems = [
            URLQueryItem(name: "relay", value: configuration.relay.absoluteString),
            URLQueryItem(name: "invite", value: invitation.inviteId), URLQueryItem(name: "digest", value: digest),
        ]
        if invitation.scanRequired == true {
            guard let scanKey, pendingInvitations[invitation.inviteId] == invitation else { throw CodexIssue.rejected }
            components.queryItems?.append(URLQueryItem(name: "key", value: scanKey))
        }
        guard let value = components.url?.absoluteString else { throw CodexIssue.incompatible }
        return value
    }

    package func start() async throws {
        if isConnected { return }
        if let starting { return try await starting.value }
        let work = Task { try await self.connect() }
        starting = work
        defer { starting = nil }
        try await work.value
    }

    private func connect() async throws {
        try await register()
        try Task.checkCancellation()
        let task = session.webSocketTask(with: configuration.relay)
        task.maximumMessageSize = 512 * 1024
        socket = task
        connected = false
        sentSequence = 0
        generation = 0
        task.resume()
        let timer = Task {
            try await Task.sleep(for: .seconds(15))
            task.cancel(with: .goingAway, reason: nil)
        }
        defer { timer.cancel() }
        let clientNonce = UUID().uuidString
        do {
            try await send(
                type: "device.hello", target: "relay",
                payload: [
                    "deviceId": identity.deviceId, "publicKey": identity.publicKey,
                    "publicKeyFingerprint": Data(SHA256.hash(data: identity.signingKey.publicKey.rawRepresentation))
                        .base64URL,
                    "lastRevocationVersion": 0,
                    "capabilities": ["snapshot.v1", "pairing-revoke.v1", "account.catalog.v1"],
                    "clientNonce": clientNonce,
                ], pairing: nil)
            let challenge = try await handshake("device.challenge", on: task)
            guard challenge["clientNonce"] as? String == clientNonce, challenge["algorithm"] as? String == "Ed25519",
                let nonce = challenge["nonce"] as? String, Data(base64URL: nonce)?.count == 32
            else { throw CodexIssue.relay("设备验证请求无效。") }
            try await send(
                type: "device.proof", target: "relay",
                payload: ["nonce": nonce, "clientNonce": clientNonce], pairing: nil)
            let accepted = try await handshake("device.accepted", on: task)
            guard accepted["nonce"] as? String == nonce, socket === task else {
                throw CodexIssue.relay("设备验证未通过。")
            }
            connected = true
            receiveTask = Task { [weak self] in
                do {
                    while !Task.isCancelled {
                        let data = try await Self.nextMessage(on: task)
                        guard let self, self.socket === task else { return }
                        try await self.receive(data)
                    }
                } catch { self?.disconnect(task) }
            }
            for grant in Array(grants.values) {
                try await send(type: grant.revoking == true ? "pairing.revoke" : "pairing.check",
                    target: "relay", payload: ["pairingId": grant.route.id], pairing: grant.route)
            }
        } catch {
            disconnect(task)
            throw error
        }
    }

    private static func nextMessage(on task: URLSessionWebSocketTask) async throws -> Data {
        switch try await task.receive() {
        case .data(let data): return data
        case .string(let text): return Data(text.utf8)
        @unknown default: throw CodexIssue.incompatible
        }
    }

    private func handshake(_ kind: String, on task: URLSessionWebSocketTask) async throws -> [String: Any] {
        let data = try await Self.nextMessage(on: task)
        guard let message = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            message["type"] as? String == kind, message["sourceDeviceId"] as? String == "relay",
            message["targetDeviceId"] as? String == identity.deviceId,
            message["tenantId"] as? String == configuration.tenantID,
            let number = message["connectionGeneration"] as? Int, number > 0,
            generation == 0 || number == generation, let payload = message["payload"] as? [String: Any]
        else { throw CodexIssue.relay("无法确认 Relay 连接。") }
        generation = number
        return payload
    }

    private func disconnect(_ task: URLSessionWebSocketTask) {
        task.cancel(with: .goingAway, reason: nil)
        guard socket === task else { return }
        connected = false
        socket = nil
        syncRoutes.removeAll()
        lastVersions.removeAll()
        incomingSequences.removeAll()
        pendingRequests.removeAll()
        devicesChanged?()
    }

    package func stop() {
        starting?.cancel()
        receiveTask?.cancel()
        receiveTask = nil
        if let socket { disconnect(socket) }
        session.invalidateAndCancel()
    }

    package func invalidateInvitation() {
        pendingInvitations.removeAll()
        pendingRequests.removeAll()
        scanKey = nil
    }

    /// Only a verified scan of the displayed invitation may enable phone management.
    package func approve(_ request: PendingPairing, scopes: [String]) async throws {
        guard let (current, payload) = pendingRequests[request.inviteId], current == request,
            let invitation = pendingInvitations[request.inviteId], invitation.expiresAt > Date(),
            request.verifiedScan == (invitation.scanRequired == true),
            request.verifiedScan ? Set(scopes) == Set(PhoneLink.scopes) :
                Set(scopes).isSubset(of: ["session.read", "account.catalog", "pool.read"]),
            Set(scopes).isSubset(of: Set(invitation.scopes)), scopes.contains("session.read"),
            Set(scopes).isSubset(of: Set(request.requestedScopes)), scopes.count == Set(scopes).count,
            !scopes.contains("pool.read") || scopes.contains("account.catalog"),
            let phoneKey = payload["phonePublicKey"] as? String,
            let phoneAgreement = payload["phoneAgreementPublicKey"] as? String
        else { throw CodexIssue.relay("请求已失效，请重新扫码。") }
        let pairingID = UUID().uuidString
        let grant: [String: Any] = [
            "tenantId": configuration.tenantID, "pairingId": pairingID,
            "pairingVersion": invitation.pairingVersion, "revocationVersion": 0,
            "inviteId": invitation.inviteId, "deviceId": identity.deviceId,
            "devicePublicKey": identity.publicKey, "agreementPublicKey": identity.agreementPublicKey,
            "phoneDeviceId": request.phoneDeviceId, "phonePublicKey": phoneKey,
            "phoneAgreementPublicKey": phoneAgreement, "nonce": request.nonce, "grantedScopes": scopes,
        ]
        let bindingHash = Data(
            SHA256.hash(
                data: try JSONSerialization.data(
                    withJSONObject: grant, options: [.sortedKeys, .withoutEscapingSlashes]))
        ).base64URL
        let route = PairingRoute(
            id: pairingID, version: invitation.pairingVersion,
            revocationVersion: 0, scopeDigest: RelayGrant.digest(scopes))
        grants[pairingID] = RelayGrant(
            tenantID: configuration.tenantID, relay: configuration.relay,
            hostID: identity.deviceId, phoneID: request.phoneDeviceId, phoneKey: phoneKey, route: route, scopes: scopes)
        if request.verifiedScan {
            guard let info = Self.phoneInfo(payload), let scanKey,
                PhoneLink.validProof(key: scanKey, request: payload) else {
                grants.removeValue(forKey: pairingID)
                throw CodexIssue.rejected
            }
            grants[pairingID]?.phoneAgreementKey = phoneAgreement
            grants[pairingID]?.device = info
        }
        do {
            try saveGrants()
            try await send(
                type: "pairing.bound", target: request.phoneDeviceId,
                payload: ["grant": grant, "bindingHash": bindingHash], pairing: route)
        } catch {
            grants.removeValue(forKey: pairingID)
            try saveGrants()
            throw error
        }
        pendingRequests.removeValue(forKey: request.inviteId)
        pendingInvitations.removeValue(forKey: request.inviteId)
        scanKey = nil
        devicesChanged?()
        let older = grants.values.filter { $0.phoneID == request.phoneDeviceId && $0.phoneKey == phoneKey && $0.route.id != pairingID }
        for old in older { try? await revokePhone(old.route.id) }
    }

    package func reject(_ request: PendingPairing) async throws {
        guard pendingRequests[request.inviteId]?.0 == request else { return }
        pendingRequests.removeValue(forKey: request.inviteId)
        pendingInvitations.removeValue(forKey: request.inviteId)
        try await send(
            type: "pairing.invite.reject", target: request.phoneDeviceId,
            payload: ["inviteId": request.inviteId, "nonce": request.nonce], pairing: nil)
    }

    private static func phoneInfo(_ payload: [String: Any]) -> LinkDevice? {
        guard let raw = payload["phoneInfo"] as? [String: Any],
            let info = try? JSONDecoder().decode(LinkDevice.self, from: PhoneLink.json(raw)), info.valid
        else { return nil }
        return info
    }

    /// Invalidate local authority before contacting the relay. An offline revocation
    /// survives relaunch and is sent again until the relay acknowledges it.
    package func revokePhone(_ id: String) async throws {
        guard var grant = grants[id] else { return }
        grant.revoking = true
        grants[id] = grant
        syncRoutes.removeValue(forKey: id)
        lastVersions.removeValue(forKey: id)
        incomingSequences.removeValue(forKey: id)
        devicesChanged?()
        try saveGrants()
        if !isConnected { try await start(); return }
        try await send(type: "pairing.revoke", target: "relay", payload: ["pairingId": id], pairing: grant.route)
    }

    package func authorized(_ command: PhoneRequest) -> Bool {
        guard isConnected, let entry = syncRoutes[command.route.id], entry.route == command.route,
            entry.generation == command.generation, entry.target == command.phoneID,
            grants[command.route.id]?.manages == true, command.expiresAt > Date() else { return false }
        return true
    }

    package func reply(to command: PhoneRequest, type: String, payload: [String: Any]) async throws {
        guard authorized(command), let grant = grants[command.route.id] else { throw CodexIssue.disconnected }
        let id = command.route.id
        var body = payload
        if type == "session.snapshot" {
            body = grant.snapshot(payload, cards: syncRoutes[id]?.cards == true, mainSwitch: syncRoutes[id]?.mainSwitch == true)
            lastVersions[id] = body["snapshotVersion"] as? Int
        } else if type == "session.event" {
            lastVersions[id] = body["nextSnapshotVersion"] as? Int
        }
        try await send(type: type, target: command.phoneID, payload: body, pairing: command.route,
            generationOverride: command.generation, sequenceOverride: nextSequence(for: id))
    }

    package func lastSnapshot(for command: PhoneRequest) -> Int? {
        guard authorized(command) else { return nil }
        return lastVersions[command.route.id]
    }

    private func receive(_ data: Data) async throws {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = object["type"] as? String
        else { throw CodexIssue.incompatible }
        guard let payload = object["payload"] as? [String: Any],
            let source = object["sourceDeviceId"] as? String
        else { return }
        switch type {
        case "pairing.invite.lookup":
            guard let inviteID = payload["inviteId"] as? String, let invitation = pendingInvitations[inviteID],
                invitation.expiresAt > Date()
            else { return }
            try await send(
                type: "pairing.invite.created", target: source,
                payload: try dictionary(invitation), pairing: nil)
        case "pairing.invite.accept":
            guard let inviteID = payload["inviteId"] as? String, let invitation = pendingInvitations[inviteID],
                invitation.expiresAt > Date(), object["tenantId"] as? String == configuration.tenantID,
                object["targetDeviceId"] as? String == identity.deviceId,
                object["pairingVersion"] as? Int == invitation.pairingVersion,
                payload["phoneDeviceId"] as? String == source,
                let key = payload["phonePublicKey"] as? String,
                let agreement = payload["phoneAgreementPublicKey"] as? String,
                key != agreement, Data(base64URL: agreement)?.count == 32,
                let nonce = payload["nonce"] as? String, Data(base64URL: nonce)?.count == 32,
                let scopes = payload["requestedScopes"] as? [String], scopes.contains("session.read"),
                Set(scopes).isSubset(of: invitation.scopes), RelayGrant.checkSignature(object, publicKey: key)
            else { return }
            let automatic = invitation.scanRequired == true
            if automatic {
                guard let scanKey, PhoneLink.validProof(key: scanKey, request: payload),
                    Set(scopes) == Set(PhoneLink.scopes), scopes.count == PhoneLink.scopes.count,
                    Self.phoneInfo(payload) != nil else {
                    try await send(type: "pairing.invite.reject", target: source,
                        payload: ["inviteId": inviteID, "nonce": nonce], pairing: nil)
                    return
                }
            }
            let request = PendingPairing(
                nonce: nonce, inviteId: inviteID, phoneDeviceId: source,
                requestedScopes: scopes, verifiedScan: automatic, displayName: Self.phoneInfo(payload)?.name ?? "iPhone")
            pendingRequests[inviteID] = (request, payload)
            observePairing?(request)
        case "pairing.revoked":
            guard source == "relay", object["targetDeviceId"] as? String == identity.deviceId,
                object["tenantId"] as? String == configuration.tenantID,
                object["connectionGeneration"] as? Int == generation,
                let route = pairingRoute(from: object), let grant = grants[route.id],
                route.version == grant.route.version, route.scopeDigest == grant.route.scopeDigest,
                route.revocationVersion > grant.route.revocationVersion,
                payload["pairingId"] as? String == route.id,
                payload["revocationVersion"] as? Int == route.revocationVersion
            else { return }
            syncRoutes.removeValue(forKey: route.id)
            outboundSequences.removeValue(forKey: route.id)
            grants.removeValue(forKey: route.id)
            lastVersions.removeValue(forKey: route.id)
            incomingSequences.removeValue(forKey: route.id)
            try saveGrants()
            devicesChanged?()
        case "error", "device.offline":
            if source == "relay", let id = object["pairingId"] as? String,
                let current = syncRoutes[id], object["connectionGeneration"] as? Int == current.generation
            {
                syncRoutes.removeValue(forKey: id)
                lastVersions.removeValue(forKey: id)
                devicesChanged?()
            }
        case "sync.request", "decision.submit", "pool.update", "catalog.update":
            guard let route = pairingRoute(from: object), let grant = grants[route.id],
                grant.authorizes(object, route: route), let number = object["connectionGeneration"] as? Int, number > 0,
                let sequence = object["sequence"] as? Int, sequence > 0,
                let expiry = object["expiresAt"] as? String, let expires = ISO8601DateFormatter().date(from: expiry)
            else { return }
            if let last = incomingSequences[route.id],
               number < last.generation || (number == last.generation && sequence <= last.sequence) { return }
            var body = payload
            if let peer = grant.phoneAgreementKey {
                guard let bytes = try? PhoneLink.open(data, local: identity.agreementKey, peer: peer, signingPublicKey: grant.phoneKey),
                    let inner = try? PhoneLink.dictionary(bytes), grant.authorizes(inner, route: route),
                    let value = inner["payload"] as? [String: Any] else { return }
                body = value
            }
            incomingSequences[route.id] = (number, sequence)
            if type != "sync.request" {
                guard grant.manages, syncRoutes[route.id]?.generation == number, let version = lastVersions[route.id],
                    let op = body["operationId"] as? String, UUID(uuidString: op) != nil else { return }
                let scope: String
                switch type {
                case "catalog.update":
                    if body["action"] as? String == "switchMain" {
                        guard syncRoutes[route.id]?.mainSwitch == true, syncRoutes[route.id]?.cards == true else { return }
                    }
                    scope = "account.manage"
                case "pool.update": scope = "pool.manage"
                default: scope = ["followUp", "pause", "resume"].contains(body["action"] as? String ?? "") ? "session.control" : "decision.submit"
                }
                guard grant.scopes.contains(scope) else { return }
                handleAction?(PhoneRequest(kind: type, phoneID: source, route: route, generation: number,
                                          payload: body, expiresAt: expires, scopes: grant.scopes, snapshotVersion: version))
                return
            }
            guard body["deviceId"] as? String == identity.deviceId,
                number >= (syncRoutes[route.id]?.generation ?? 0) else { return }
            let newConnection = syncRoutes[route.id]?.generation != number
            syncRoutes[route.id] = (target: source, route: route, generation: number,
                                     cards: body["accountCards"] as? Bool == true, mainSwitch: body["mainSwitch"] as? Bool == true)
            let info = grant.manages ? Self.phoneInfo(body) : nil
            if newConnection || (info != nil && grant.device != info) {
                grants[route.id]?.lastConnected = Date()
                if let info { grants[route.id]?.device = info }
                try saveGrants()
                devicesChanged?()
            }
            guard let snapshot = provideSync?(body), let version = snapshot["snapshotVersion"] as? Int else { return }
            lastVersions[route.id] = version
            try await send(type: "session.snapshot", target: source, payload: grant.snapshot(snapshot, cards: syncRoutes[route.id]?.cards == true, mainSwitch: syncRoutes[route.id]?.mainSwitch == true), pairing: route,
                           generationOverride: number, sequenceOverride: nextSequence(for: route.id))
        default: observeFrame?(data)
        }
    }

    package func publishSnapshot(payload: [String: Any]) async {
        for (pairingID, entry) in syncRoutes {
            guard let grant = grants[pairingID], grant.route == entry.route, grant.revoking != true,
                syncRoutes[pairingID]?.generation == entry.generation,
                let version = payload["snapshotVersion"] as? Int, version >= (lastVersions[pairingID] ?? 0) else { continue }
            lastVersions[pairingID] = version
            do {
                try await send(
                    type: "session.snapshot", target: entry.target, payload: grant.snapshot(payload, cards: entry.cards, mainSwitch: entry.mainSwitch),
                    pairing: entry.route, generationOverride: entry.generation,
                    sequenceOverride: nextSequence(for: pairingID))
            } catch {
                if syncRoutes[pairingID]?.generation == entry.generation { syncRoutes.removeValue(forKey: pairingID) }
            }
        }
    }

    private func send(
        type: String, target: String, payload: [String: Any], pairing: PairingRoute?,
        generationOverride: Int? = nil, sequenceOverride: Int? = nil
    ) async throws {
        guard let socket, connected || type == "device.hello" || type == "device.proof"
        else { throw CodexIssue.relay("连接已断开，请重新生成二维码。") }
        sentSequence += 1
        let timestamp = Date()
        let formatter = ISO8601DateFormatter()
        var frame: [String: Any] = [
            "protocol": 1, "schemaVersion": 1, "type": type, "messageId": UUID().uuidString,
            "tenantId": configuration.tenantID, "sourceDeviceId": identity.deviceId, "targetDeviceId": target,
            "connectionGeneration": generationOverride ?? generation, "sequence": sequenceOverride ?? sentSequence,
            "sentAt": formatter.string(from: timestamp),
            "expiresAt": formatter.string(from: timestamp.addingTimeInterval(30)),
            "payload": payload,
        ]
        if let pairing {
            frame["pairingId"] = pairing.id
            frame["pairingVersion"] = pairing.version
            frame["revocationVersion"] = pairing.revocationVersion
            frame["scopeDigest"] = pairing.scopeDigest
        }
        let unsigned = try JSONSerialization.data(
            withJSONObject: frame, options: [.sortedKeys, .withoutEscapingSlashes])
        frame["signature"] = try identity.signingKey.signature(for: unsigned).base64URL
        var data = try JSONSerialization.data(withJSONObject: frame, options: [.sortedKeys, .withoutEscapingSlashes])
        if let pairing, let peer = grants[pairing.id]?.phoneAgreementKey,
            ["session.snapshot", "session.event", "decision.receipt", "catalog.receipt", "host.status"].contains(type) {
            data = try PhoneLink.seal(data, local: identity.agreementKey, peer: peer, signer: identity.signingKey)
        }
        guard data.count <= 512 * 1024 else { throw CodexIssue.incompatible }
        try await socket.send(.data(data))
    }

    private func nextSequence(for pairingID: String) -> Int {
        let next = (outboundSequences[pairingID] ?? 0) + 1
        outboundSequences[pairingID] = next
        return next
    }

    private func pairingRoute(from object: [String: Any]) -> PairingRoute? {
        guard let id = object["pairingId"] as? String, let version = object["pairingVersion"] as? Int,
            let revocation = object["revocationVersion"] as? Int, let digest = object["scopeDigest"] as? String
        else { return nil }
        return PairingRoute(id: id, version: version, revocationVersion: revocation, scopeDigest: digest)
    }

    private func post(path: String, body: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: configuration.api.appending(path: path)); request.httpMethod = "POST";
        request.setValue("Bearer \(configuration.bootstrapToken)", forHTTPHeaderField: "Authorization");
        request.setValue("application/json", forHTTPHeaderField: "Content-Type");
        request.httpBody = try JSONSerialization.data(
            withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CodexIssue.relay("无效的 HTTP 响应") }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 { throw CodexIssue.relay("注册令牌无效，请检查 服务器配置。") }
            throw CodexIssue.relay("服务暂时不可用（HTTP \(http.statusCode)）。")
        }
        guard let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CodexIssue.relay("响应格式无效。")
        }
        return result
    }

    private func dictionary(_ invitation: PairInvitation) throws -> [String: Any] {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        return try JSONSerialization.jsonObject(with: encoder.encode(invitation)) as? [String: Any] ?? [:]
    }

}

package struct PairingRoute: Sendable, Codable, Equatable {
    package let id: String; package let version: Int; package let revocationVersion: Int;
    package let scopeDigest: String
}

package struct HostRelayIdentity: Sendable {
    package let deviceId: String
    package let signingKey: Curve25519.Signing.PrivateKey
    package let agreementKey: Curve25519.KeyAgreement.PrivateKey
    package var publicKey: String { signingKey.publicKey.rawRepresentation.base64URL }
    package var agreementPublicKey: String { agreementKey.publicKey.rawRepresentation.base64URL }
    static let displayName = "LongRun Mac"
    package var fingerprint: String {
        SHA256.hash(data: signingKey.publicKey.rawRepresentation).prefix(8).enumerated().map {
            ($0.offset > 0 && $0.offset.isMultiple(of: 2) ? " " : "") + String(format: "%02X", $0.element)
        }.joined()
    }

    package init() { deviceId = UUID().uuidString.uppercased(); signingKey = .init(); agreementKey = .init() }
    private init(id: String, signing: Data, agreement: Data) throws {
        deviceId = id; signingKey = try .init(rawRepresentation: signing);
        agreementKey = try .init(rawRepresentation: agreement)
    }
    package static func load() throws -> HostRelayIdentity {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.molmind.LongRun.mac.relay.v1", kSecAttrAccount as String: "host",
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?; let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data,
            let fields = try? JSONSerialization.jsonObject(with: data) as? [String: String], let id = fields["id"],
            let signing = fields["signing"], let agreement = fields["agreement"]
        {
            guard let s = Data(base64Encoded: signing), let a = Data(base64Encoded: agreement) else {
                throw CodexIssue.keychain
            }
            return try HostRelayIdentity(id: id, signing: s, agreement: a)
        }
        guard status == errSecItemNotFound else { throw CodexIssue.keychain }
        let value = HostRelayIdentity();
        let data = try JSONSerialization.data(withJSONObject: [
            "id": value.deviceId, "signing": value.signingKey.rawRepresentation.base64EncodedString(),
            "agreement": value.agreementKey.rawRepresentation.base64EncodedString(),
        ])
        var item = query; item[kSecValueData as String] = data; item.removeValue(forKey: kSecReturnData as String);
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw CodexIssue.keychain }
        return value
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

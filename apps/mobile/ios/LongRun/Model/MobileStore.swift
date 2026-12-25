import Foundation
import Observation

@MainActor @Observable
final class MobileStore {
    var devices: [DeviceState] = []
    var selectedId: String?
    var alert: String?
    var storageFailed = false
    let isDemo: Bool
    @ObservationIgnored private var vault: LocalVault?
    @ObservationIgnored private var retired: [String: Int] = [:]
    @ObservationIgnored private var running = false
    @ObservationIgnored private var draftSave: Task<Void, Never>?
    @ObservationIgnored private var loops: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var channels: [String: DeviceChannel] = [:]
    @ObservationIgnored private var demoTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var serial: [String: UUID] = [:]

    var phone: PhoneIdentity? { vault?.phone }
    var selected: DeviceState? { device(selectedId ?? "") ?? devices.first }
    func device(_ id: String) -> DeviceState? { devices.first { $0.id == id } }

    init() {
        isDemo = false
        load()
    }

    #if DEBUG && targetEnvironment(simulator)
        init(samples: [DeviceState]) {
            isDemo = true
            devices = samples
            selectedId = devices.first?.id
        }
    #endif

    func load() {
        do {
            let local = try LocalVault.open()
            let cache = try local.read()
            vault = local
            retired = cache.retiredPairings
            devices = cache.records.map {
                var device = DeviceState(record: $0)
                device.failClosed(.offline)
                return device
            }
            selectedId = devices.first?.id
            storageFailed = false
            if running { devices.forEach { reconnect($0.id) } }
        } catch {
            storageFailed = true
        }
    }

    func pending(at now: Date) -> [SessionKey] {
        devices.flatMap { device in
            (device.snapshot?.instances ?? []).flatMap { instance in
                instance.sessions.compactMap { session -> SessionKey? in
                    guard let prompt = session.pendingDecision, prompt.expiresAt > now else { return nil }
                    let key = SessionKey(deviceId: device.id, codexInstanceId: instance.id, sessionId: session.id)
                    let handled = device.record.operations.contains { operation in
                        operation.key == key && operation.matches(prompt) && operation.state == .observed
                    }
                    return handled ? nil : key
                }
            }
        }
    }

    func add(_ binding: DeviceBinding) throws {
        guard !isDemo, let phone, binding.phoneDeviceId == phone.id, Scope.valid(binding.scopes),
            retired[binding.id] == nil, !storageFailed
        else { throw ClientError.rejected }
        guard devices.isEmpty || devices.first?.binding.tenantId == binding.tenantId else { throw ClientError.rejected }
        guard !devices.contains(where: { $0.binding.id == binding.id }) else { throw ClientError.duplicate }
        let replacement = DeviceState(record: Checkpoint(binding: binding))
        if let index = devices.firstIndex(where: { $0.id == binding.deviceId }) {
            let original = devices[index]
            guard binding.sealed == true, binding.management,
                original.binding.devicePublicKey == binding.devicePublicKey,
                original.binding.agreementPublicKey == binding.agreementPublicKey,
                original.binding.relay == binding.relay else { throw ClientError.duplicate }
            devices[index] = replacement
            retired[original.binding.id] = original.binding.revocationVersion
            do { try persist() } catch {
                devices[index] = original
                retired[original.binding.id] = nil
                throw error
            }
        } else {
            devices.append(replacement)
            do { try persist() } catch { devices.removeLast(); throw error }
        }
        selectedId = binding.deviceId
        if running { reconnect(binding.deviceId) }
    }

    func resume() {
        guard !running, !storageFailed else { return }
        running = true
        if !isDemo { devices.forEach { reconnect($0.id) } }
    }

    func suspend() {
        guard running else { return }
        draftSave?.cancel()
        running = false
        if isDemo { return }
        for id in devices.map(\.id) { stop(id) }
        try? persist()
    }

    func renamePhone(_ alias: String) {
        let name = String(alias.trimmed.prefix(48))
        guard (name.isEmpty || name.isLabel), !isDemo,
              name != (UserDefaults.standard.string(forKey: PhoneIdentity.aliasKey) ?? "") else { return }
        UserDefaults.standard.set(name, forKey: PhoneIdentity.aliasKey)
        for device in devices where device.binding.sealed == true && device.ready(at: .now) {
            if let channel = channels[device.id] { Task { try? await channel.sync(prior: device.record) } }
        }
    }

    func refresh(_ id: String) {
        if isDemo { return }
        reconnect(id)
    }

    func reconnect(_ id: String) {
        guard running, !isDemo, !storageFailed, device(id) != nil else { return }
        stop(id)
        let token = UUID()
        serial[id] = token
        loops[id] = Task { [weak self] in
            var delay = 1
            while !Task.isCancelled, let self, self.serial[id] == token {
                do {
                    try await self.runChannel(id, token: token)
                } catch {
                    guard !Task.isCancelled, self.serial[id] == token else { return }
                    let wasReady = self.device(id)?.link == .ready
                    let wasRevoking = self.device(id)?.link == .revoking
                    self.setUnavailable(id)
                    if error as? ClientError == .revoked {
                        self.forget(id, confirmed: true)
                        return
                    }
                    if wasRevoking { self.alert = "未收到撤销确认，请在 Mac 上核对" }
                    if self.storageFailed { return }
                    if wasReady { delay = 1 }
                    try? await Task.sleep(for: .seconds(delay) + .milliseconds(Int.random(in: 0...500)))
                    delay = min(delay * 2, 60)
                }
            }
        }
    }

    private func runChannel(_ id: String, token: UUID) async throws {
        guard let phone, let previous = device(id)?.record else { throw ClientError.offline }
        let channel = try DeviceChannel(previous.binding, phone: phone)
        channels[id] = channel
        defer {
            channel.close()
            if channels[id] === channel { channels[id] = nil }
        }
        try change(id) { $0.link = .connecting }
        let features = try await channel.authenticate(after: previous.generation)
        guard serial[id] == token else { return }
        try change(id) { try $0.authenticate(generation: channel.generation, capabilities: features) }
        try persist()
        try await channel.sync(prior: previous)
        while !Task.isCancelled, serial[id] == token, let current = device(id) {
            let timeout = current.link == .ready ? max(0.1, current.freshUntil.timeIntervalSinceNow) : 12
            do {
                let delivery = try await channel.receive(timeout: timeout)
                guard serial[id] == token else { return }
                let expired = try change(id) { device in
                    let now = Date()
                    let changed = device.expireReceipts(at: now)
                    try device.accept(delivery, now: now)
                    return changed
                }
                if case .status = delivery.message, !expired { continue }
                try persist()
            } catch ClientError.stale {
                guard serial[id] == token, let last = device(id), last.link == .ready else { throw ClientError.stale }
                try change(id) { $0.failClosed(.resyncRequired) }
                try persist()
                try await channel.sync(prior: last.record)
            }
        }
    }

    func storeText(_ input: AnswerInput, ticket: Ticket) {
        guard !storageFailed else { return }
        try? change(ticket.key.deviceId) { $0.updateDraft(input, ticket: ticket, now: .now) }
        draftSave?.cancel()
        draftSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            try? self?.persist()
        }
    }

    func submit(_ ticket: Ticket, input: AnswerInput) async throws {
        let id = ticket.key.deviceId
        let channel = channels[id]
        guard !storageFailed, isDemo || (running && channel?.generation == ticket.generation)
        else { throw ClientError.offline }
        let command = try change(id) { try $0.prepare(ticket, input: input, now: .now) }
        #if DEBUG && targetEnvironment(simulator)
            if isDemo {
                let key = command.operationId
                demoTasks[key] = Task { [weak self] in
                    await self?.simulate(command)
                    self?.demoTasks[key] = nil
                }
                return
            }
        #endif
        try persist()
        guard let channel else { throw ClientError.offline }
        do {
            try await channel.submit(command)
        } catch {
            if channels[id] === channel { reconnect(id) }
            throw ClientError.disconnected
        }
    }

    func savePool(
        deviceId: String, poolId: String?, name: String, members: Set<String>, version: Int,
        generation: Int, deleting: Bool = false
    ) async throws {
        let channel = channels[deviceId]
        guard !storageFailed, isDemo || (running && channel?.generation == generation)
        else { throw ClientError.offline }
        let edit = try change(deviceId) {
            try $0.preparePool(
                id: poolId, name: name, members: members, expectedVersion: version,
                expectedGeneration: generation, now: .now, deleting: deleting)
        }
        #if DEBUG && targetEnvironment(simulator)
            if isDemo { try change(deviceId) { try $0.simulate(edit) }; return }
        #endif
        guard let channel else { throw ClientError.offline }
        try await waitForCatalog(deviceId, operation: edit.operationId, channel: channel) {
            try await channel.update(edit)
        }
    }

    func updateAccount(_ account: CatalogAccount, device: DeviceState, action: AccountEdit.Action, poolId: String? = nil) async throws {
        let id = device.id
        let channel = channels[id]
        guard !storageFailed, isDemo || (running && channel?.generation == device.generation),
            let version = device.snapshot?.catalogVersion else { throw ClientError.offline }
        let edit = try change(id) {
            try $0.prepareAccount(account, action: action, poolId: poolId, version: version,
                                  expectedGeneration: device.generation, now: .now)
        }
        #if DEBUG && targetEnvironment(simulator)
            if isDemo { try change(id) { try $0.simulate(edit) }; return }
        #endif
        guard let channel else { throw ClientError.offline }
        try await waitForCatalog(id, operation: edit.operationId, channel: channel) {
            try await channel.update(edit)
        }
    }

    func reorderAccounts(_ accounts: [CatalogAccount], device: DeviceState) async throws {
        let id = device.id
        let channel = channels[id]
        guard !storageFailed, isDemo || (running && channel?.generation == device.generation),
            let version = device.snapshot?.catalogVersion else { throw ClientError.offline }
        let edit = try change(id) {
            try $0.prepareReorder(accounts, version: version, expectedGeneration: device.generation, now: .now)
        }
        #if DEBUG && targetEnvironment(simulator)
            if isDemo { try change(id) { try $0.simulate(edit) }; return }
        #endif
        guard let channel else { throw ClientError.offline }
        try await waitForCatalog(id, operation: edit.operationId, channel: channel) {
            try await channel.update(edit)
        }
    }

    private func waitForCatalog(_ deviceId: String, operation: String, channel: DeviceChannel,
                                send: () async throws -> Void) async throws {
        do {
            try await send()
            let deadline = Date().addingTimeInterval(25)
            while let state = device(deviceId), channels[deviceId] === channel,
                  state.catalogBusy, Date() < deadline {
                try await Task.sleep(for: .milliseconds(80))
            }
            guard let state = device(deviceId), channels[deviceId] === channel else { throw ClientError.disconnected }
            if let failure = state.catalogFailure, failure.operationId == operation { throw ClientError.catalog(failure.error) }
            guard state.confirmedPoolOperationId == operation || state.confirmedAccountOperationId == operation else {
                throw ClientError.timedOut
            }
        } catch ClientError.catalog(let message) {
            throw ClientError.catalog(message)
        } catch {
            if channels[deviceId] === channel { reconnect(deviceId) }
            throw ClientError.timedOut
        }
    }

    func revoke(_ id: String) async {
        if isDemo { forget(id, confirmed: true); return }
        guard let channel = channels[id], device(id)?.ready(at: .now) == true else {
            alert = ClientError.offline.localizedDescription
            return
        }
        do {
            try change(id) { $0.failClosed(.revoking) }
            try persist()
            try await channel.revoke()
            try await Task.sleep(for: .seconds(12))
            if device(id)?.link == .revoking { throw ClientError.timedOut }
        } catch {
            if channels[id] === channel {
                alert = "未收到撤销确认，请在 Mac 上核对"
                reconnect(id)
            }
        }
    }

    func forget(_ id: String, confirmed: Bool = false) {
        guard let binding = device(id)?.binding else { return }
        stop(id)
        devices.removeAll { $0.id == id }
        retired[binding.id] = binding.revocationVersion
        if selectedId == id { selectedId = devices.first?.id }
        do { try persist() } catch { return }
        if confirmed { alert = "\(binding.displayName) 已撤销配对" }
    }

    private func stop(_ id: String) {
        serial[id] = nil
        loops.removeValue(forKey: id)?.cancel()
        channels.removeValue(forKey: id)?.close()
        setUnavailable(id)
    }

    private func setUnavailable(_ id: String) {
        try? change(id) { $0.failClosed(.offline) }
    }

    @discardableResult
    func change<T>(_ id: String, _ body: (inout DeviceState) throws -> T) throws -> T {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { throw ClientError.revoked }
        var device = devices[index]
        let result = try body(&device)
        devices[index] = device
        return result
    }

    private func persist() throws {
        if isDemo { return }
        do {
            guard let vault, !storageFailed else { throw ClientError.storage }
            try vault.write(.init(records: devices.map(\.record), retiredPairings: retired))
        } catch {
            storageFailed = true
            devices.map(\.id).forEach(stop)
            throw ClientError.storage
        }
    }
}

import Foundation
import LongRunCore
import OSLog

package typealias JSON = [String: Any]
private let authLogger = Logger(subsystem: "com.molmind.LongRun", category: "codex-login")

/// Default-account reads and isolated sessions share framing only. The former
/// require an explicit history capability for thread metadata.
@MainActor package class CodexChannel {
    private let mainMonitor: Bool
    private let history: Bool
    let readOnly: Bool
    private let relay: Relay?
    private let stream: Stdio?
    private let session: URLSession
    private var socket: URLSessionWebSocketTask?
    fileprivate var receiving: Task<Void, Never>?
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var deadlines: [Int: Task<Void, Never>] = [:]
    private var remote: RemoteSession?
    private var joining = false
    private var remoteRevoked = false
    package var remoteInvalidated: Bool { remoteRevoked || remote?.failed == true }
    private(set) var remoteWriteAttempts = 0
    var observeEphemeralReply: ((String, String) -> Void)?
    enum Evidence: Equatable {
        case limit(thread: String, turn: String, retrying: Bool)
        case terminal(thread: String, turn: String, status: String, limit: Bool)
    }
    var observeEvidence: ((Evidence) -> Void)?
    package var observeRemotePrompt: ((RemotePrompt) -> Void)?
    package var observeRemoteReceipt: ((RemoteActionReceipt) -> Void)?
    fileprivate var logins: [String: Bool] = [:]
    fileprivate var loginErrors: [String: String] = [:]
    // Some supported app-server builds send a null or omitted loginId in the
    // completion notification. Each connection has one foreground login, so
    // the active request is a safe compatibility fallback.
    fileprivate var awaitingLoginID: String?
    init(stream: Stdio, readOnly: Bool, history: Bool = false, mainMonitor: Bool = false) {
        self.mainMonitor = mainMonitor
        self.history = history
        self.stream = stream
        self.readOnly = readOnly
        relay = nil
        session = URLSession(configuration: .ephemeral)
    }

    init(endpoint: Endpoint) throws {
        guard endpoint.validSocket() else { throw CodexIssue.ownership }
        stream = nil
        mainMonitor = false
        history = false
        readOnly = false
        relay = try Relay(endpoint: endpoint)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 20
        session = URLSession(configuration: config)
    }

    /// A verified owner must opt in for one specific thread. Passive readers
    /// and ordinary desktop connections never acquire response rights.
    package func configureRemoteManagement(sessionID: String, target: Target) async throws {
        guard !readOnly, receiving != nil, remote == nil, !joining, !remoteInvalidated else {
            throw CodexIssue.ownership
        }
        joining = true
        defer { joining = false }
        let scope = try verifiedScope(target)
        try await verifyRemoteAccount(scope)
        try await remoteThread(target, scope: scope)
        try Task.checkCancellation()
        guard !remoteInvalidated, receiving != nil else { throw CodexIssue.disconnected }
        let session = try RemoteSession(sessionID: sessionID, target: target, scope: scope)
        remote = session
        do {
            // Pending server requests can be replayed before the resume result. Stage
            // them until the host confirms that it joined the intended thread.
            if !scope.ephemeral {
                let joined = try await request("thread/resume", ["threadId": target.thread, "excludeTurns": true])
                guard let thread = joined["thread"] as? JSON, thread["id"] as? String == target.thread,
                    thread["modelProvider"] as? String == scope.provider, remote === session
                else { throw CodexIssue.ownership }
            }
            let events = try await reconcileRemoteHistory(session)
            try Task.checkCancellation()
            guard try verifiedScope(target) == scope else { throw CodexIssue.ownership }
            guard remote === session, receiving != nil else { throw CodexIssue.disconnected }
            session.ready = true
            publish(events + session.ledger.pending.map(RemoteSession.Event.prompt), for: session)
        } catch {
            invalidateRemote()
            throw error
        }
    }

    /// A terminal turn can be several pages behind the current one. Read only metadata
    /// for the authorized thread, and never use a newer turn as proof for an older one.
    private func reconcileRemoteHistory(_ session: RemoteSession) async throws -> [RemoteSession.Event] {
        guard !session.scope.ephemeral else { return [] }
        var missing = Set(
            session.ledger.prompts.values.compactMap { prompt in
                prompt.state == .committed || prompt.state == .delivered ? prompt.turnID : nil
            })
        var events = [RemoteSession.Event]()
        var args: JSON = ["threadId": session.target.thread, "limit": 50, "itemsView": "notLoaded"]
        var cursors = Set<String>()
        while !missing.isEmpty {
            let page = try await request("thread/turns/list", args)
            guard remote === session, let turns = page["data"] as? [JSON] else { throw CodexIssue.incompatible }
            for turn in turns {
                guard let id = turn["id"] as? String, let status = turn["status"] as? String,
                    missing.remove(id) != nil
                else { continue }
                events += try session.terminal(turn: id, status: status)
            }
            guard let next = page["nextCursor"] as? String else { break }
            guard !next.isEmpty, cursors.insert(next).inserted else { throw CodexIssue.incompatible }
            args["cursor"] = next
        }
        return events
    }

    /// Revoking a binding never interrupts Codex or removes the user's native prompt.
    private func invalidateRemote() {
        remoteRevoked = true
        remote = nil
    }

    package var remotePrompts: [RemotePrompt] {
        guard let remote, remote.ready, !remote.failed else { return [] }
        return remote.ledger.pending
    }

    package func remoteLedgerSnapshot() -> RemotePromptLedger { remote?.ledger ?? RemotePromptLedger() }

    @discardableResult
    package func claimRemotePrompt(
        promptID: UUID, claimantID: String, sessionID: String, threadID: String, turnID: String,
        expectedRevision: String
    ) throws -> RemotePrompt {
        guard !readOnly, let remote else { throw CodexIssue.ownership }
        return try remote.claim(
            promptID: promptID, claimantID: claimantID, sessionID: sessionID, threadID: threadID,
            turnID: turnID, expectedRevision: expectedRevision)
    }

    /// Only a fresh commit can emit a frame. A lost send stays uncertain, even when
    /// the caller retries with the same operation ID or a new connection resumes.
    package func respondToRemote(_ request: RemoteActionRequest,
                                 validate: @MainActor () throws -> Void = {}) async throws -> RemoteActionResult {
        guard !readOnly, let session = remote else { throw CodexIssue.ownership }
        let preview = try session.preview(request)
        guard case .committed(let candidate) = preview else { return preview }
        let payload = try RemoteWire.response(candidate.requestID, decision: request.decision)
        let active: Bool
        do {
            active = try await remoteTurnIsWaiting(promptID: request.promptID, session: session)
            try Task.checkCancellation()
            guard remote === session, receiving != nil else { throw CodexIssue.disconnected }
            guard try verifiedScope(session.target) == session.scope else { throw CodexIssue.ownership }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // If the account, host or thread can no longer be verified, require a fresh binding.
            if remote === session { invalidateRemote() }
            throw error
        }
        guard active else {
            let latest = try session.preview(request)
            if case .committed = latest { throw CodexIssue.rejected }
            return latest
        }
        // No suspension between the final scope check, durable commit and consumption
        // of the one-shot right to send. A competing operation sees a receipt instead.
        try validate()
        let result = try session.commit(request)
        guard case .committed(let committed) = result else { return result }
        publish([.receipt(committed)], for: session)
        guard remote === session, receiving != nil else { throw CodexIssue.disconnected }
        try Task.checkCancellation()
        try validate()
        remoteWriteAttempts += 1
        try await send(payload)
        guard remote === session else { throw CodexIssue.disconnected }
        let delivered = try session.delivered(request.id)
        publish([.receipt(delivered)], for: session)
        return .committed(delivered)
    }

    private func publish(_ events: [RemoteSession.Event], for session: RemoteSession) {
        for event in events where remote === session && session.ready {
            switch event {
            case .prompt(let prompt): observeRemotePrompt?(prompt)
            case .receipt(let receipt): observeRemoteReceipt?(receipt)
            case .ephemeralReply(let turn, let text): observeEphemeralReply?(turn, text)
            }
        }
    }

    private func connectTransport() async throws {
        if let stream {
            receiving = Task { [weak self] in
                var buffer = Data()
                for await bytes in stream.frames {
                    if Task.isCancelled { break }
                    buffer.append(bytes)
                    guard buffer.count <= 16 * 1024 * 1024 else { break }
                    while let newline = buffer.firstIndex(of: 10) {
                        let frame = Data(buffer[..<newline])
                        buffer.removeSubrange(...newline)
                        self?.receive(frame)
                    }
                }
                self?.close()
            }
        } else if let relay {
            let url = try await relay.start()
            let task = session.webSocketTask(with: url)
            task.maximumMessageSize = 16 * 1024 * 1024
            socket = task
            task.resume()
            receiving = Task { [weak self] in
                do {
                    while !Task.isCancelled {
                        let frame = try await task.receive()
                        switch frame {
                        case .string(let text): self?.receive(Data(text.utf8))
                        case .data(let data): self?.receive(data)
                        @unknown default: throw CodexIssue.incompatible
                        }
                    }
                } catch { self?.close() }
            }
        } else {
            throw CodexIssue.disconnected
        }
    }

    private func send(_ data: Data) async throws {
        if let stream {
            try stream.send(data)
        } else if let socket {
            try await socket.send(.string(String(decoding: data, as: UTF8.self)))
        } else {
            throw CodexIssue.disconnected
        }
    }

    func initialize(home: URL, store: String?) async throws {
        do {
            try await connectTransport()
            let result = try await request(
                "initialize",
                [
                    "clientInfo": [
                        "name": "longrun", "title": "LongRun",
                        "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                            ?? "dev",
                    ],
                    "capabilities": ["experimentalApi": true],
                ])
            guard let path = result["codexHome"] as? String,
                URL(fileURLWithPath: path).resolvingSymlinksInPath().path == home.resolvingSymlinksInPath().path
            else {
                throw CodexIssue.ownership
            }
            try await send(Data(#"{"method":"initialized"}"#.utf8))
            guard let store else { return }
            let config = try await request("config/read", ["includeLayers": false])
            guard (config["config"] as? JSON)?["cli_auth_credentials_store"] as? String == store else {
                throw CodexIssue.isolated
            }
        } catch {
            close()
            throw error
        }
    }

    package func close() {
        if remote != nil || joining { invalidateRemote() }
        observeRemotePrompt = nil
        observeRemoteReceipt = nil
        observeEphemeralReply = nil
        receiving?.cancel()
        receiving = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session.invalidateAndCancel()
        relay?.stop()
        stream?.end()
        let waiting = pending.values
        pending.removeAll()
        deadlines.values.forEach { $0.cancel() }
        deadlines.removeAll()
        for continuation in waiting { continuation.resume(throwing: CodexIssue.disconnected) }
    }

    func request(_ method: String, _ params: JSON = [:], timeout: Int = 18) async throws -> JSON {
        try Task.checkCancellation()
        if readOnly {
            switch method {
            case "initialize": break
            case "config/read" where params.count == 1 && params["includeLayers"] as? Bool == false: break
            case "model/list" where params.count == 1 && params["includeHidden"] as? Bool == false: break
            case "thread/loaded/list" where mainMonitor: break
            case "thread/queue/list" where mainMonitor && params["limit"] as? Int == 1: break
            case "thread/read" where mainMonitor && params["includeTurns"] as? Bool == false: break
            case "account/read" where params["refreshToken"] as? Bool == false && params.count == 1: break
            case "account/rateLimits/read" where !history && params["threadId"] == nil: break
            case "thread/list" where history && params["currentAccountOnly"] as? Bool == false
                && params["useStateDbOnly"] as? Bool == true && params["archived"] as? Bool == false: break
            case "thread/turns/list" where mainMonitor && params["itemsView"] as? String == "notLoaded"
                && params["limit"] as? Int == 1 && params["deferImages"] as? Bool == true: break
            default: throw CodexIssue.ownership
            }
        }
        guard receiving != nil else { throw CodexIssue.disconnected }
        if method == "thread/unsubscribe", let session = remote, params["threadId"] as? String == session.target.thread
        {
            invalidateRemote()
        }
        nextID += 1
        let id = nextID
        let payload = try JSONSerialization.data(
            withJSONObject: ["id": id, "method": method, "params": params] as JSON)
        let data = try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            deadlines[id] = Task { [weak self] in
                do {
                    try Task.checkCancellation()
                    try await self?.send(payload)
                    try await Task.sleep(for: .seconds(timeout))
                    self?.finish(id, with: .failure(CodexIssue.timeout))
                } catch is CancellationError {} catch { self?.finish(id, with: .failure(CodexIssue.disconnected)) }
            }
        }
        guard let message = try JSONSerialization.jsonObject(with: data) as? JSON else { throw CodexIssue.rejected }
        if let result = message["result"] as? JSON { return result }
        if (method == "account/read" || method == "account/rateLimits/read"),
           let error = message["error"] as? JSON, Self.authenticationFailed(error) {
            throw CodexIssue.login
        }
        throw CodexIssue.rejected
    }

    // Never use generic RPC failures, network errors or quota exhaustion to launch a browser.
    static func authenticationFailed(_ error: JSON) -> Bool {
        let data = error["data"] as? JSON
        if error["code"] as? Int == 401 || data?["statusCode"] as? Int == 401 ||
            data?["httpStatusCode"] as? Int == 401 || data?["codexErrorInfo"] as? String == "unauthorized" {
            return true
        }
        let message = (error["message"] as? String ?? "").lowercased()
        return ["401 unauthorized", "token_expired", "refresh_token_expired", "refresh_token_reused",
                "refresh_token_invalidated", "invalid_grant"].contains { message.contains($0) }
    }

    private func finish(_ id: Int, with result: Result<Data, Error>) {
        deadlines.removeValue(forKey: id)?.cancel()
        pending.removeValue(forKey: id)?.resume(with: result)
    }

    private func receive(_ data: Data) {
        guard let message = try? JSONSerialization.jsonObject(with: data) as? JSON else { return }
        if let method = message["method"] as? String {
            if let session = remote, let params = message["params"] as? JSON {
                do {
                    if method == "account/updated"
                        || (params["threadId"] as? String == session.target.thread
                            && (method == "thread/closed" || method == "thread/archived"))
                    {
                        invalidateRemote()
                        return
                    }
                    let events = try session.receive(method: method, id: message["id"], params: params)
                    publish(events, for: session)
                } catch {
                    // Conflicting requests or a failed checkpoint disable only remote writes.
                    invalidateRemote()
                }
            }
            if method == "account/login/completed", let p = message["params"] as? JSON,
                let success = p["success"] as? Bool
            {
                authLogger.info("account/login/completed success=\(success, privacy: .public)")
                let error = p["error"] as? String
                if let id = p["loginId"] as? String {
                    logins[id] = success
                    if let error { loginErrors[id] = error }
                } else if let id = awaitingLoginID {
                    logins[id] = success
                    if let error { loginErrors[id] = error }
                }
            }
            if let p = message["params"] as? JSON, let thread = p["threadId"] as? String {
                if method == "error", let turn = p["turnId"] as? String, let retry = p["willRetry"] as? Bool,
                    (p["error"] as? JSON)?["codexErrorInfo"] as? String == "usageLimitExceeded"
                {
                    observeEvidence?(.limit(thread: thread, turn: turn, retrying: retry))
                }
                if method == "turn/completed", let turn = p["turn"] as? JSON, let id = turn["id"] as? String,
                    let status = turn["status"] as? String
                {
                    let limit = (turn["error"] as? JSON)?["codexErrorInfo"] as? String == "usageLimitExceeded"
                    observeEvidence?(.terminal(thread: thread, turn: id, status: status, limit: limit))
                }
            }
            // Server-side questions and approvals are acknowledged only through
            // respondToRemote after the host commits a verified decision.
        } else if let id = message["id"] as? Int {
            finish(id, with: .success(data))
        }
    }

}

@MainActor package final class CodexConnection: CodexChannel {
    package let profile: ProfileHome
    package let endpoint: Endpoint

    init(standby: Backend) throws {
        guard let stream = standby.stream, standby.running else { throw CodexIssue.ownership }
        profile = standby.profile
        endpoint = standby.endpoint
        super.init(stream: stream, readOnly: false)
    }

    package init(_ profile: ProfileHome, endpoint: Endpoint) throws {
        guard endpoint.validSocket(), try Endpoint.current(profile) == endpoint else { throw CodexIssue.ownership }
        self.profile = try profile.runtime(for: endpoint)
        self.endpoint = endpoint
        try super.init(endpoint: endpoint)
    }

    package func connect() async throws {
        try await initialize(home: profile.home, store: profile.store)
    }

    package func isSignedOut() async throws -> Bool {
        let response = try await request("account/read", ["refreshToken": false])
        return response["account"] is NSNull
    }

    static func loginURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw), url.scheme == "https",
            url.host == "auth.openai.com" || url.host == "chatgpt.com",
            url.user == nil, url.password == nil, url.port == nil
        else { return nil }
        return url
    }

    func signIn(open: (URL) -> Bool) async throws {
        guard endpoint.desktop == nil, !profile.test else { throw CodexIssue.ownership }
        authLogger.info("account/login/start requested")
        let response = try await request("account/login/start", ["type": "chatgpt"])
        try await completeLogin(response, open: open)
    }
}

extension CodexChannel {
    func completeLogin(_ response: JSON, open: (URL) -> Bool) async throws {
        // Current servers return a loginId. Older compatible servers may omit
        // it, while still sending account/login/completed on this connection.
        let serverID = response["loginId"] as? String
        let id = serverID ?? UUID().uuidString
        awaitingLoginID = id
        defer {
            awaitingLoginID = nil
            logins.removeValue(forKey: id)
            loginErrors.removeValue(forKey: id)
        }
        do {
            try Task.checkCancellation()
            guard let raw = response["authUrl"] as? String, let url = CodexConnection.loginURL(raw)
            else { throw CodexIssue.incompatible }
            guard open(url) else { throw CodexIssue.login }
            authLogger.info("authorization browser opened")
            for _ in 0..<600 {
                if let success = logins.removeValue(forKey: id) {
                    guard success else {
                        let error = loginErrors.removeValue(forKey: id)?.lowercased() ?? ""
                        if error.contains("keyring") || error.contains("keychain") || error.contains("persist_failed") {
                            throw CodexIssue.keychain
                        }
                        throw CodexIssue.login
                    }
                    return
                }
                guard receiving != nil else { throw CodexIssue.disconnected }
                try await Task.sleep(for: .milliseconds(500))
            }
            authLogger.error("authorization timed out")
            throw CodexIssue.timeout
        } catch {
            // Also cancel a pending official callback if the panel operation was cancelled.
            authLogger.error("authorization failed or was cancelled")
            _ = await Task { try? await self.cancelLogin(serverID) }.value
            throw error
        }
    }

    private func cancelLogin(_ id: String?) async throws {
        guard let id else { return }
        _ = try await request("account/login/cancel", ["loginId": id])
    }
}

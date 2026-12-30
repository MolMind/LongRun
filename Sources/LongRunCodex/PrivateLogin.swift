import AppKit
import ApplicationServices
import Carbon
import Foundation

/// A short-lived Chromium profile used only for a saved web login. It is
/// separate from the user's normal browser profile and runs in incognito mode.
/// The DevTools connection is loopback-only and is never exposed as a command
/// line argument containing a credential.
private final class ChromiumLogin: @unchecked Sendable {
    private let process: Process
    private let port: Int
    private let temporaryDirectory: URL
    private let lock = NSLock()
    private var socket: URLSessionWebSocketTask?
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var failed: Error?


    init(browser: PrivateLogin.Browser, url: URL) throws {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browser.rawValue),
              let executable = Bundle(url: app)?.executableURL else { throw CodexIssue.missing }
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appending(path: "LongRunPrivateLogin-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        port = Int.random(in: 49152...65535)
        process = Process()
        process.executableURL = executable
        process.arguments = [
            "--user-data-dir=" + temporaryDirectory.path,
            "--incognito", "--no-first-run", "--no-default-browser-check",
            "--disable-extensions", "--remote-debugging-address=127.0.0.1",
            "--remote-debugging-port=\(port)", url.absoluteString,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    private func endpoint(_ path: String) async throws -> (Data, URLResponse) {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            throw CodexIssue.login
        }
        return try await URLSession.shared.data(from: url)
    }

    private func connect() async throws -> URLSessionWebSocketTask {
        if let socket { return socket }
        for _ in 0..<120 {
            try Task.checkCancellation()
            if !process.isRunning { throw CodexIssue.login }
            if let (data, _) = try? await endpoint("/json/list"),
               let list = try? JSONSerialization.jsonObject(with: data) as? [JSON],
               let page = list.first(where: {
                   ($0["type"] as? String) == "page" &&
                   ($0["url"] as? String)?.hasPrefix("https://auth.openai.com/") == true &&
                   ($0["webSocketDebuggerUrl"] as? String) != nil
               }),
               let raw = page["webSocketDebuggerUrl"] as? String,
               let url = URL(string: raw) {
                let task = URLSession.shared.webSocketTask(with: url)
                socket = task
                task.resume()
                receive(task)
                return task
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CodexIssue.timeout
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                if case .string(let raw) = message,
                   let data = raw.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(with: data) as? JSON,
                   let id = object["id"] as? Int {
                    resolve(id, result: object)
                }
                receive(task)
            case .failure(let error):
                fail(error)
            }
        }
    }

    private func resolve(_ id: Int, result: JSON) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        lock.unlock()
        guard let data = try? JSONSerialization.data(withJSONObject: result, options: []) else {
            continuation?.resume(throwing: CodexIssue.login)
            return
        }
        continuation?.resume(returning: data)
    }

    private func fail(_ error: Error) {
        lock.lock()
        failed = error
        let continuations = pending.values
        pending.removeAll()
        lock.unlock()
        continuations.forEach { $0.resume(throwing: error) }
    }

    private func reserveRequest() -> (Int, Error?) {
        lock.withLock {
            nextID += 1
            return (nextID, failed)
        }
    }

    private func send(_ method: String, _ params: JSON = [:]) async throws -> JSON {
        let task = try await connect()
        let (id, error) = reserveRequest()
        if let error { throw error }
        var message: JSON = ["id": id, "method": method]
        if !params.isEmpty { message["params"] = params }
        let data = try JSONSerialization.data(withJSONObject: message, options: [])
        let raw = String(decoding: data, as: UTF8.self)
        let response: Data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            lock.withLock { pending[id] = continuation }
            task.send(.string(raw)) { [weak self] error in
                if let error { self?.resolveSendFailure(id, error: error) }
            }
        }
        guard let object = try JSONSerialization.jsonObject(with: response) as? JSON else {
            throw CodexIssue.login
        }
        return object
    }

    private func resolveSendFailure(_ id: Int, error: Error) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(throwing: error)
    }

    func evaluate(_ expression: String) async throws -> String? {
        let response = try await send("Runtime.evaluate", [
            "expression": expression, "returnByValue": true, "awaitPromise": false,
        ])
        guard let result = response["result"] as? JSON,
              let value = result["result"] as? JSON else { throw CodexIssue.login }
        if result["exceptionDetails"] != nil { throw CodexIssue.login }
        return value["value"] as? String
    }

    func finish() {
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }
}

/// Codex owns the external OAuth callback. Open the URL only after creating
/// a private window, never by passing it to the default URL handler.
@MainActor
package final class PrivateLogin {
    enum Browser: String, CaseIterable {
        case safari = "com.apple.Safari", chrome = "com.google.Chrome", edge = "com.microsoft.edgemac"

        var title: String {
            switch self {
            case .safari: "Safari"
            case .chrome: "Chrome"
            case .edge: "Edge"
            }
        }

        static func choose(preferred: String?, installed: Set<String>, accessible: Bool) -> Browser? {
            let available = allCases.filter { installed.contains($0.rawValue) && ($0 != .safari || accessible) }
            if let preferred = available.first(where: { $0.rawValue == preferred }), preferred.usesChromiumAutomation {
                return preferred
            }
            return available.first(where: { $0.usesChromiumAutomation }) ?? available.first
        }

        var usesChromiumAutomation: Bool { self != .safari }

        // Safari exposes no private-mode flag in its scripting dictionary.
        // Use the explicit New Private Window command and accept exactly one
        // new window. Do not fall back to a keystroke or a normal document.
        static let safariSource = """
        on loginwindow(windowID, tabID, actionName, payload, privateTitle)
            with timeout of 5 seconds
                if actionName is "open" then
                    tell application id "com.apple.Safari"
                        activate
                        set previousIDs to id of every window
                    end tell
                    tell application "System Events" to tell process "Safari"
                        set fileMenu to menu 1 of menu bar item 3 of menu bar 1
                        click menu item privateTitle of fileMenu
                    end tell
                    tell application id "com.apple.Safari"
                        repeat 30 times
                            set currentIDs to id of every window
                            if (count of currentIDs) > (count of previousIDs) then exit repeat
                            delay 0.05
                        end repeat
                        if (count of currentIDs) is not ((count of previousIDs) + 1) then return "stop"
                        set newID to item 1 of currentIDs
                        if newID is in previousIDs then return "stop"
                        set loginWindow to window id newID
                        if (count of tabs of loginWindow) is not 1 then return "stop"
                        set URL of tab 1 of loginWindow to payload
                        return (newID as text) & ":1"
                    end tell
                end if
                tell application id "com.apple.Safari"
                    set loginWindow to window id (windowID as integer)
                    if (count of tabs of loginWindow) is not 1 then return "stop"
                    set loginTab to tab 1 of loginWindow
                    if (URL of loginTab) does not start with "https://auth.openai.com/" then return "stop"
                    return do JavaScript payload in loginTab
                end tell
            end timeout
        end loginwindow
        """

        var source: String {
            if self == .safari { return Self.safariSource }
            return """
            on loginwindow(windowID, tabID, actionName, payload, privateTitle)
                with timeout of 5 seconds
                    tell application id "\(rawValue)"
                        if actionName is "open" then
                            set loginWindow to make new window with properties {mode:"incognito"}
                            if mode of loginWindow is not "incognito" then return "stop"
                            if (count of tabs of loginWindow) is not 1 then return "stop"
                            set loginTab to active tab of loginWindow
                            set handle to ((id of loginWindow) as text) & ":" & ((id of loginTab) as text)
                            set URL of loginTab to payload
                            activate
                            return handle
                        end if
                        set loginWindow to window id (windowID as integer)
                        if mode of loginWindow is not "incognito" then return "stop"
                        if (count of tabs of loginWindow) is not 1 then return "stop"
                        set loginTab to active tab of loginWindow
                        if (id of loginTab as text) is not tabID then return "stop"
                        set here to URL of loginTab
                        if actionName is "close" then
                            if here starts with "https://auth.openai.com/" or here starts with "http://localhost:1455/" or here starts with "http://127.0.0.1:1455/" then close loginTab
                            return "done"
                        end if
                        if here does not start with "https://auth.openai.com/" then return "stop"
                        return execute loginTab javascript payload
                    end tell
                end timeout
            end loginwindow
            """
        }
    }

    private let browser: Browser
    private let script: NSAppleScript?
    private let privateTitle: String
    private var chromium: ChromiumLogin?
    private var windowID = "", tabID = ""
    private let nonce = UUID().uuidString
    package var name: String { browser.title }

    package init?() {
        let workspace = NSWorkspace.shared
        let preferred = workspace.urlForApplication(toOpen: URL(string: "https://auth.openai.com/")!)
            .flatMap { Bundle(url: $0)?.bundleIdentifier }
        let installed = Set(Browser.allCases.map(\.rawValue).filter {
            workspace.urlForApplication(withBundleIdentifier: $0) != nil
        })
        guard let browser = Browser.choose(preferred: preferred, installed: installed, accessible: AXIsProcessTrusted()) else {
            return nil
        }
        self.browser = browser
        script = browser.usesChromiumAutomation ? nil : NSAppleScript(source: browser.source)
        if !browser.usesChromiumAutomation, script == nil { return nil }
        privateTitle = Bundle(path: "/Applications/Safari.app")?.localizedString(
            forKey: "CV2-YC-yYw.title", value: "New Private Window", table: "MainMenu") ?? "New Private Window"
    }

    // Credential values stay out of AppleScript source, process arguments and clipboard.
    private func invoke(_ payload: String, action: String = "fill") -> String? {
        guard let script else { return nil }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite),
            eventID: AEEventID(kASSubroutineEvent), targetDescriptor: nil,
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(.init(string: "loginwindow"), forKeyword: AEKeyword(keyASSubroutineName))
        let arguments = NSAppleEventDescriptor.list()
        arguments.insert(.init(string: windowID), at: 1)
        arguments.insert(.init(string: tabID), at: 2)
        arguments.insert(.init(string: action), at: 3)
        arguments.insert(.init(string: payload), at: 4)
        arguments.insert(.init(string: privateTitle), at: 5)
        event.setParam(arguments, forKeyword: AEKeyword(keyDirectObject))
        var error: NSDictionary?
        let result = script.executeAppleEvent(event, error: &error)
        return error == nil ? result.stringValue : nil
    }

    static func accepts(_ url: URL) -> Bool {
        guard url.scheme == "https", url.host == "auth.openai.com", url.port == nil,
              url.user == nil, url.password == nil, url.path == "/oauth/authorize",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        func parameter(_ key: String) -> String? {
            let matches = items.filter { $0.name == key }
            return matches.count == 1 ? matches[0].value : nil
        }
        guard let callback = parameter("redirect_uri"),
              ["http://localhost:1455/auth/callback", "http://127.0.0.1:1455/auth/callback"].contains(callback),
              parameter("response_type") == "code", parameter("code_challenge_method") == "S256",
              parameter("code_challenge")?.isEmpty == false, parameter("state")?.isEmpty == false,
              parameter("client_id")?.isEmpty == false else { return false }
        return true
    }

    package func open(_ url: URL) -> Bool {
        guard windowID.isEmpty, chromium == nil, CodexConnection.loginURL(url.absoluteString) == url else { return false }
        if browser.usesChromiumAutomation {
            do {
                chromium = try ChromiumLogin(browser: browser, url: url)
                return true
            } catch {
                chromium = nil
                return false
            }
        }
        guard let handle = invoke(url.absoluteString, action: "open") else { return false }
        let ids = handle.components(separatedBy: ":")
        guard ids.count == 2, ids.allSatisfy({ Int($0) != nil }) else { return false }
        windowID = ids[0]
        tabID = ids[1]
        return true
    }

    package func finish() {
        // Chromium shares cookies until the last incognito window closes.
        // Only close the exact tab we opened, and only on a login URL.
        if chromium == nil, browser != .safari, !windowID.isEmpty { _ = invoke("", action: "close") }
        chromium?.finish()
        chromium = nil
        windowID = ""
        tabID = ""
    }

    enum Step: String { case email, password, totp }

    package func fill(_ login: WebLogin, for url: URL) async {
        guard Self.accepts(url), !windowID.isEmpty || chromium != nil else { return }
        if let chromium {
            await fillChromium(login, for: url, session: chromium)
            return
        }
        var step = Step.email
        for _ in 0..<120 {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            // Probe with no password or code. Recheck the same conditions when
            // filling, and send each value at most once per login attempt.
            guard let probe = Self.formScript(step, value: nil, email: login.email, nonce: nonce) else { return }
            switch invoke(probe) {
            case "wait": continue
            case "ready": break
            default: return
            }
            let value: String
            switch step {
            case .email: value = login.email
            case .password: value = login.password
            case .totp:
                let now = Date()
                guard let code = login.code(at: now) else { return }
                if login.oneTime == nil && Int(now.timeIntervalSince1970) % 30 >= 27 { continue }
                value = code
            }
            guard !Task.isCancelled, let js = Self.formScript(step, value: value, email: login.email, nonce: nonce)
            else { return }
            guard invoke(js) == "submitted" else { return }
            switch step {
            case .email: step = .password
            case .password:
                guard login.oneTime != nil || login.saved.secret != nil else { return }
                step = .totp
            case .totp: return
            }
        }
    }

    private func fillChromium(_ login: WebLogin, for url: URL, session: ChromiumLogin) async {
        var step = Step.email
        var transientStops = 0
        for _ in 0..<120 {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard let probe = Self.formScript(step, value: nil, email: login.email, nonce: nonce) else { return }
            let status: String
            do { status = try await session.evaluate(probe) ?? "stop" }
            catch { continue }
            switch status {
            case "wait": continue
            case "ready": break
            case "stop":
                // The hosted form briefly exposes an incomplete React form
                // during navigation. Re-probe for a short window before
                // abandoning the login attempt.
                transientStops += 1
                if transientStops < 20 { continue }
                return
            default: return
            }
            transientStops = 0
            let value: String
            switch step {
            case .email: value = login.email
            case .password: value = login.password
            case .totp:
                let now = Date()
                guard let code = login.code(at: now) else { return }
                if login.oneTime == nil && Int(now.timeIntervalSince1970) % 30 >= 27 { continue }
                value = code
            }
            guard !Task.isCancelled,
                  let js = Self.formScript(step, value: value, email: login.email, nonce: nonce)
            else { return }
            do {
                let result = try await session.evaluate(js)
                guard result == "submitted" else { return }
            } catch {
                // A successful click can destroy the current document before
                // CDP returns the evaluation result. Continue with the next
                // page instead of abandoning the login attempt.
                continue
            }
            switch step {
            case .email: step = .password
            case .password:
                guard login.oneTime != nil || login.saved.secret != nil else { return }
                step = .totp
            case .totp: return
            }
        }
    }

    // Check the origin again inside the same synchronous evaluation as the
    // write. Stop on ambiguous forms, user input, navigation or consent.
    static func formScript(_ step: Step, value: String?, email: String, nonce: String) -> String? {
        guard let data = try? JSONEncoder().encode([step.rawValue, value, email, nonce]) else { return nil }
        return #"""
        (() => {
          if (location.origin !== 'https://auth.openai.com') return 'stop';
          if (window !== top) return 'wait';
          const [step, value, email, nonce] = \#(String(decoding: data, as: UTF8.self));
          const path = location.pathname;
          const marker = 'longrun.login';
          if (step !== 'email' && sessionStorage.getItem(marker) !== nonce) return 'stop';
          if (document.readyState === 'loading') return 'wait';
          const visible = e => e.getClientRects().length && !e.disabled && !e.readOnly;
          const fields = [...document.querySelectorAll('input')].filter(visible);
          let targets;
          if (step === 'email' && ['/log-in', '/log-in-or-create-account'].includes(path)) {
            targets = fields.filter(e => e.type === 'email' || e.autocomplete === 'username');
          } else if (step === 'password' && path === '/log-in/password') {
            if (!document.body.innerText.toLowerCase().split(/\s+/).includes(email.toLowerCase()) &&
                ![...document.querySelectorAll('input[name="username"], input[type="email"]')]
                  .some(e => e.value.toLowerCase() === email.toLowerCase())) return 'wait';
            targets = fields.filter(e => e.type === 'password' && e.autocomplete !== 'new-password');
          } else if (step === 'totp' && /^\/mfa(?:-|\/|$)/.test(path) &&
                     /authenticator|totp|验证器|身份验证应用/i.test(path + ' ' + document.body.innerText)) {
            targets = fields.filter(e => e.autocomplete === 'one-time-code' || e.name === 'code');
          } else return ['/oauth/authorize','/log-in','/log-in-or-create-account','/log-in/password'].includes(path)
                     ? 'wait' : 'stop';
          if (!targets.length) return 'wait';
          const field = targets[0], form = field.form;
          if (targets.length !== 1 || !form) return 'wait';
          if (field.value) return 'stop';
          if (form.target && form.target !== '_self') return 'stop';
          if (!form.action || new URL(form.action).origin !== location.origin) return 'stop';
          if (form.method !== 'post') return 'wait';
          const buttons = [...form.querySelectorAll('button[type="submit"],input[type="submit"]')]
            .filter(b => b.getClientRects().length && !b.hasAttribute('formaction') &&
                         !b.hasAttribute('formmethod') && !b.hasAttribute('formtarget'));
          const usable = buttons.filter(b => {
            if (b.form !== form) return false;
            const label = String(b.innerText || b.value || '').toLowerCase() + ' ' +
                          String(b.name || '').toLowerCase();
            return !/(google|apple|microsoft|phone|passkey|sso)/.test(label);
          });
          if (usable.length !== 1) return 'wait';
          const submit = usable[0];
          if (value === null) return 'ready';
          Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(field, value);
          field.dispatchEvent(new Event('input', {bubbles:true}));
          field.dispatchEvent(new Event('change', {bubbles:true}));
          if (field.value !== value) return 'stop';
          if (step === 'email') sessionStorage.setItem(marker, nonce);
          if (step === 'totp') sessionStorage.removeItem(marker);
          if (submit.disabled) {
            let attempts = 0;
            const timer = setInterval(() => {
              if (!submit.disabled) {
                clearInterval(timer);
                submit.click();
              } else if (++attempts >= 80) {
                clearInterval(timer);
              }
            }, 25);
          } else submit.click();
          return 'submitted';
        })()
        """#
    }
}

import AppKit
import ApplicationServices

/// Ephemeral only. Never pass the draft to the app server or a URL.
package struct MainDraft: Identifiable, Sendable {
    package let id = UUID()
    package let text: String
    package let thread: String
    let selection: CFRange?
    let source: pid_t

    static func route(_ url: URL, allowed: Set<String>?) -> String? {
        guard let scheme = url.scheme, ["app", "codex"].contains(scheme) else { return nil }
        let fragment = url.fragment ?? ""
        let path = fragment.hasPrefix("/local/") ? fragment : url.path
        let parts = path.split(separator: "/")
        guard parts.count == 2, parts[0] == "local" else { return nil }
        let thread = String(parts[1])
        guard UUID(uuidString: thread) != nil, allowed?.contains(thread) ?? true else { return nil }
        return thread
    }

    enum Action { case wait, preserve, restored, fill }
    func action(thread current: String?, value: String?) -> Action {
        guard current == thread, let value else { return .wait }
        if value == text { return .restored }
        return value.isEmpty ? .fill : .preserve
    }

    static func composer(role: String, classes: [String], hint: String) -> Bool {
        guard role == "AXTextArea", !["search", "filter", "搜索", "筛选", "terminal", "终端"]
            .contains(where: hint.lowercased().contains) else { return false }
        return classes.contains("ProseMirror") || ["ask codex", "message codex", "向 codex", "后续问题", "follow-up"]
            .contains(where: hint.lowercased().contains)
    }
}

@MainActor extension Desktop {
    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private static func child(_ element: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attribute(element, key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    // Only inspect the focused composer and its own document. Never search other windows.
    private static func editor(_ app: NSRunningApplication, allowed: Set<String>?) -> (AXUIElement, String, String)? {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        guard let field = child(root, "AXFocusedUIElement"),
              let role = attribute(field, "AXRole") as? String,
              MainDraft.composer(role: role, classes: attribute(field, "AXDOMClassList") as? [String] ?? [],
                hint: ["AXPlaceholderValue", "AXDescription", "AXTitle"].compactMap { attribute(field, $0) as? String }.joined(separator: " "))
        else { return nil }
        var node = field
        for _ in 0..<48 {
            guard let parent = child(node, "AXParent") else { return nil }
            node = parent
            if attribute(node, "AXRole") as? String == "AXWebArea" {
                let raw = attribute(node, "AXURL")
                guard let url = raw as? URL ?? (raw as? String).flatMap(URL.init(string:)),
                      let thread = MainDraft.route(url, allowed: allowed),
                      let text = attribute(field, "AXValue") as? String else { return nil }
                return (field, thread, text)
            }
        }
        return nil
    }

    package static func captureDraft(endpoint: Endpoint?, threads: [String], manualMain: Bool = false,
                                     manualAccount: UUID? = nil) -> MainDraft? {
        let manual = manualMain || manualAccount != nil
        guard AXIsProcessTrusted(), manual || !threads.isEmpty else { return nil }
        if let manualAccount {
            guard !manualMain, let endpoint, endpoint.isNative, running(manualAccount) == endpoint else { return nil }
        }
        let app = endpoint.map { application($0) } ?? (try? mainApplication())
        guard let app, !manualMain || (try? mainApplication()) == app else { return nil }
        let known = threads.isEmpty ? nil : editor(app, allowed: Set(threads))
        // For an explicitly requested window change the focused local
        // conversation can be idle and absent from the live turn inventory.
        guard let (field, thread, text) = known ?? (manual ? editor(app, allowed: nil) : nil) else { return nil }
        var selection: CFRange?
        if let value = attribute(field, "AXSelectedTextRange"), CFGetTypeID(value) == AXValueGetTypeID() {
            var range = CFRange()
            if AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0,
               range.location <= text.utf16.count, range.length <= text.utf16.count - range.location { selection = range }
        }
        return MainDraft(text: text, thread: thread, selection: selection, source: app.processIdentifier)
    }

    package static func restoreDraft(_ draft: MainDraft, destination: Endpoint?, account: UUID?) async -> Bool {
        guard AXIsProcessTrusted(), destination != nil || account == nil,
              let app = destination.map({ application($0) }) ?? (try? mainApplication()),
              let start = app.launchDate, app.processIdentifier != draft.source else { return false }
        func valid() -> Bool {
            guard !Task.isCancelled, !app.isTerminated, app.launchDate == start else { return false }
            if let account { return running(account) == destination }
            if let destination { return mainEndpoint() == destination }
            return mainEndpoint() == nil && (try? mainApplication()) == app
        }
        guard valid() else { return false }
        var navigated = false
        for attempt in 0..<40 {
            guard valid() else { return false }
            let current = editor(app, allowed: [draft.thread])
            switch draft.action(thread: current?.1, value: current?.2) {
            case .preserve: return false
            case .restored: return true
            case .wait:
                if attempt == 4, app.isActive, !navigated,
                   CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) > 1,
                   CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown) > 1 {
                    // Address only this renderer, never the system-wide default URL handler.
                    let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL),
                        targetDescriptor: NSAppleEventDescriptor(processIdentifier: app.processIdentifier),
                        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
                    event.setParam(NSAppleEventDescriptor(string: "codex://threads/" + draft.thread), forKeyword: AEKeyword(keyDirectObject))
                    do { _ = try event.sendEvent(options: [.noReply, .neverInteract], timeout: 1) }
                    catch { return false }
                    navigated = true
                }
            case .fill:
                guard let field = current?.0, valid(),
                      let check = editor(app, allowed: [draft.thread]), CFEqual(field, check.0), check.2.isEmpty,
                      AXUIElementSetAttributeValue(field, "AXValue" as CFString, draft.text as CFString) == .success
                else { return false }
                try? await Task.sleep(for: .milliseconds(180))
                guard valid(), let after = editor(app, allowed: [draft.thread]),
                      CFEqual(after.0, field), after.2 == draft.text else { return false }
                if var range = draft.selection, let value = AXValueCreate(.cfRange, &range) {
                    _ = AXUIElementSetAttributeValue(field, "AXSelectedTextRange" as CFString, value)
                }
                return true
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return false
    }
}

extension Desktop {
    // Deliver navigation only to the specific newly opened client. Never
    // synthesize keystrokes, and never send a user message during navigation.
    package static func reopenConversation(_ thread: String?) {
        guard let thread, UUID(uuidString: thread) != nil, let app = try? mainApplication() else { return }
        let started = app.launchDate
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !app.isTerminated, app.launchDate == started, (try? mainApplication()) == app,
                  app.isActive, CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) > 1.5,
                  CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown) > 1.5 else { return }
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL),
                targetDescriptor: NSAppleEventDescriptor(processIdentifier: app.processIdentifier),
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            event.setParam(NSAppleEventDescriptor(string: "codex://threads/" + thread), forKeyword: AEKeyword(keyDirectObject))
            _ = try? event.sendEvent(options: [.noReply, .neverInteract], timeout: 1)
        }
    }
}

extension Desktop {
    /// The phone cannot confirm the condition of the Mac's editor on behalf
    /// of its user. Fail closed when the focused composer cannot be inspected.
    package static func canRestartRemotely(_ endpoint: Endpoint, threads: [String]) -> Bool {
        guard mainEndpoint() == endpoint, let app = application(endpoint), AXIsProcessTrusted(),
              CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) > 5,
              CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown) > 5,
              let windows = attribute(AXUIElementCreateApplication(app.processIdentifier), "AXWindows") as? [AXUIElement],
              windows.count == 1, let (_, _, text) = editor(app, allowed: Set(threads)) else { return false }
        return text.isEmpty
    }
}

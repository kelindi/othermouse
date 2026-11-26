import AppKit
import TCUProtocol

/// "Set Up for Me" on the Chrome step: in a new window of the user's Chrome, Other Mouse opens chrome://extensions,
/// turns on Developer mode and loads the extension with Load unpacked, its cursor showing each step. Chrome stays in
/// front: the user watches, and the file dialog (another process) only takes keys from the front app.
/// Chrome ignores chrome:// URLs passed from outside (`open`, command line), so the address bar is typed into instead.
/// Guards: every keystroke first checks that Chrome is still the front app, Esc stops the run, and success means the
/// extension reached Other Mouse (its native host opened a socket), not just that Chrome listed it.
/// English Chrome only (it finds controls by their titles); other languages fall back to the manual steps.
@MainActor
enum ChromeSetup {
    /// `TCU_CHROME_BUNDLE_ID` points it at another Chromium (tests use Chrome for Testing, never the user's Chrome).
    static let bundleID = ProcessInfo.processInfo.environment["TCU_CHROME_BUNDLE_ID"] ?? "com.google.Chrome"

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ m: String) { errorDescription = m }
    }

    /// Opens chrome://extensions in a new Chrome window. Returns Chrome's AX element, the window and the app ref.
    @discardableResult
    static func openExtensionsPage() async throws -> (AXUIElement, AXUIElement, AppRef) {
        let expected = ExpectedActivations.shared.begin(bundleID: bundleID, .intended)  // Chrome in front on purpose
        defer { ExpectedActivations.shared.end(expected) }
        let chrome = try await launch()
        let pid = chrome.processIdentifier
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)  // expose web content
        let ref = AppRef(pid: pid, bundleIdentifier: bundleID)
        chrome.activate()
        _ = try await wait("Chrome in front") { isFront ? true : nil }
        let before = (attr(app, kAXWindowsAttribute) as? [AXUIElement])?.count ?? 0
        try key(45, .maskCommand)  // ⌘N: a window of our own, the user's tabs stay as they were
        let window = try await wait("a new Chrome window") { () -> AXUIElement? in
            guard ((attr(app, kAXWindowsAttribute) as? [AXUIElement])?.count ?? 0) > before else { return nil }
            return attr(app, kAXFocusedWindowAttribute) as! AXUIElement?
        }
        let omnibox = try await wait("the address bar") {
            find(window) { str($0, kAXRoleAttribute) == "AXTextField" && str($0, kAXDescriptionAttribute).lowercased().contains("address") }
        }
        await act(ref, omnibox) {
            AXUIElementSetAttributeValue(omnibox, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(omnibox, kAXValueAttribute as CFString, "chrome://extensions" as CFString)
        }
        try key(36)  // Return
        _ = try await wait("the Extensions page") { str(window, kAXTitleAttribute).hasPrefix("Extensions") ? true : nil }
        return (app, window, ref)
    }

    static func run(extensionDir: URL) async throws {
        cancelled = false
        let expected = ExpectedActivations.shared.begin(bundleID: bundleID, .intended)
        defer { ExpectedActivations.shared.end(expected) }
        let esc = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { MainActor.assumeIsolated { ChromeSetup.cancelled = true } }
        }
        defer { esc.map(NSEvent.removeMonitor) }
        let hostsBefore = hostSockets()
        let (_, window, ref) = try await openExtensionsPage()
        await post(.sessionStarted(ref))
        do {
            let toggle = try await wait("the Developer mode switch") {
                find(window) { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXTitleAttribute) == "Developer mode" }
            }
            if (attr(toggle, kAXValueAttribute) as? Int) != 1 {
                await act(ref, toggle) { AXUIElementPerformAction(toggle, kAXPressAction as CFString) }
            }
            let load = try await wait("Load unpacked") {
                find(window) { str($0, kAXRoleAttribute) == "AXButton" && str($0, kAXTitleAttribute) == "Load unpacked" }
            }
            await act(ref, load) { AXUIElementPerformAction(load, kAXPressAction as CFString) }
            let select = try await wait("the folder picker") {
                find(window) { str($0, kAXRoleAttribute) == "AXButton" && ["Select", "Open"].contains(str($0, kAXTitleAttribute)) }
            }
            try key(5, [.maskCommand, .maskShift])  // ⌘⇧G: Go to Folder
            let field = try await wait("Go to Folder") { () -> AXUIElement? in
                guard let f = attr(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) as! AXUIElement?,
                      ["AXTextField", "AXComboBox"].contains(str(f, kAXRoleAttribute)) else { return nil }
                return f
            }
            AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, extensionDir.path as CFString)
            try await Task.sleep(for: .milliseconds(250))
            try key(36)  // Return: go there
            try await Task.sleep(for: .milliseconds(800))
            await act(ref, select) { AXUIElementPerformAction(select, kAXPressAction as CFString) }
            _ = try await wait("the extension to load", seconds: 10) {
                find(window) { str($0, kAXRoleAttribute) == "AXStaticText" && (attr($0, kAXValueAttribute) as? String) == PolicyStyle.productName }
            }
            // Loaded is not connected: wait for the extension to start our native host (a new socket).
            do {
                _ = try await wait("", seconds: 10) { hostSockets().subtracting(hostsBefore).isEmpty ? nil : true }
            } catch is Failure {
                throw Failure("Chrome loaded the extension, but it can't reach \(PolicyStyle.productName). Install the connector, then reload the extension.")
            }
        } catch {
            await post(.turnEnded(conversationID: nil))
            throw error
        }
        try? await Task.sleep(for: .milliseconds(600))  // the cursor rests on the result for a beat
        await post(.turnEnded(conversationID: nil))
    }

    // MARK: helpers

    private static func launch() async throws -> NSRunningApplication {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }
        let withWindows = running.first { app in  // a second copy can linger without windows
            (attr(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute) as? [AXUIElement])?.isEmpty == false
        }
        if let app = withWindows ?? running.first { return app }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { throw Failure("Chrome isn't installed.") }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        try await Task.sleep(for: .seconds(1.5))  // first window
        return app
    }

    /// The agent cursor glides to `element` and presses there, then `perform` runs.
    private static func act(_ ref: AppRef, _ element: AXUIElement, _ perform: () -> Void) async {
        let point = center(element)
        await post(.willAct(ref, kind: "click", screenPoint: point, clickCount: 1))
        perform()
        await post(.didAct(ref, kind: "click", screenPoint: point))
        try? await Task.sleep(for: .milliseconds(450))
    }

    private static func post(_ e: AgentActivityEvent) async { await AgentActivityHub.shared.post(e) }

    /// Set by Esc (a global key monitor while the setup runs).
    static var cancelled = false
    private static var isFront: Bool { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID }

    /// The native host's sockets: one appears when an extension connects (packages/browser/src/native-host/host.ts).
    private static func hostSockets() -> Set<String> {
        let dir = ProcessInfo.processInfo.environment["TCU_BROWSER_SOCKET_DIR"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tcu/browser/sockets").path
        return Set(((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".sock") })
    }

    /// Polls `probe` every 150 ms until it returns a value, for up to `seconds`.
    private static func wait<T>(_ what: String, seconds: Double = 8, _ probe: () -> T?) async throws -> T {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if cancelled { throw Failure("Stopped with Esc.") }
            if let v = probe() { return v }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw Failure("Couldn't find \(what) in Chrome.")
    }

    /// Keys go to the front app (Chrome): its file dialog runs in another process and ignores keys posted to Chrome.
    /// So each key first checks Chrome is still in front; otherwise it would land in whatever app the user switched to.
    private static func key(_ code: CGKeyCode, _ flags: CGEventFlags = []) throws {
        if cancelled { throw Failure("Stopped with Esc.") }
        guard isFront else { throw Failure("Stopped because another app came to the front.") }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
    }

    private static func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
    }
    private static func str(_ e: AXUIElement, _ a: String) -> String { attr(e, a) as? String ?? "" }
    private static func find(_ e: AXUIElement, depth: Int = 0, _ match: (AXUIElement) -> Bool) -> AXUIElement? {
        if match(e) { return e }
        guard depth < 45 else { return nil }
        for k in attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            if let f = find(k, depth: depth + 1, match) { return f }
        }
        return nil
    }
    /// The element's centre in global screen points, top-left origin (what `willAct` takes).
    private static func center(_ e: AXUIElement) -> CGPoint? {
        var p = CGPoint.zero, s = CGSize.zero
        guard let pv = attr(e, kAXPositionAttribute), let sv = attr(e, kAXSizeAttribute),
              AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &s) else { return nil }
        return CGPoint(x: p.x + s.width / 2, y: p.y + s.height / 2)
    }
}

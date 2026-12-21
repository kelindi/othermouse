import AppKit
import TCUProtocol

/// "Set Up" on the Chrome step: in a new window of the chosen profile of the user's Chrome, Other Mouse opens
/// chrome://extensions, turns on Developer mode and loads the extension with Load unpacked, its cursor showing each step.
/// Chrome stays in front: the user watches, and the file dialog (another process) only takes keys from the front app.
/// Chrome ignores chrome:// URLs passed from outside (`open`, command line), so the address bar is typed into instead.
/// The window is opened in a profile with `--profile-directory` (a running Chrome gets it through its process
/// singleton), which also skips the profile picker when Chrome starts.
/// Guards: every keystroke first checks that Chrome is still the front app, Esc stops the run, each step is checked
/// before the next, and success means the extension reached Other Mouse (a new connector socket that accepts a
/// connection), not just that Chrome listed it. English Chrome only (it finds controls by their titles); other
/// languages fall back to the manual steps.
@MainActor
enum ChromeSetup {
    /// `TCU_CHROME_BUNDLE_ID` points it at another Chromium (tests use Chrome for Testing, never the user's Chrome).
    static let bundleID = ProcessInfo.processInfo.environment["TCU_CHROME_BUNDLE_ID"] ?? "com.google.Chrome"

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ m: String) { errorDescription = m }
    }

    /// Opens chrome://extensions in a new Chrome window, in `profile` (a profile folder such as "Profile 3") or, without
    /// one, in the profile Chrome last used. Returns Chrome's AX element, the window and the app ref.
    @discardableResult
    static func openExtensionsPage(profile: String? = nil) async throws -> (AXUIElement, AXUIElement, AppRef) {
        let expected = ExpectedActivations.shared.begin(bundleID: bundleID, .intended)  // Chrome in front on purpose
        defer { ExpectedActivations.shared.end(expected) }
        let (chrome, window) = try await newWindow(profile: profile)
        let ref = AppRef(pid: chrome.processIdentifier, bundleIdentifier: bundleID)
        let omnibox = try await wait("the address bar") {
            find(window) { str($0, kAXRoleAttribute) == "AXTextField" && str($0, kAXDescriptionAttribute).lowercased().contains("address") }
        }
        await act(ref, omnibox) {
            AXUIElementSetAttributeValue(omnibox, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(omnibox, kAXValueAttribute as CFString, "chrome://extensions" as CFString)
        }
        try key(36)  // Return
        _ = try await wait("the Extensions page") { str(window, kAXTitleAttribute).hasPrefix("Extensions") ? true : nil }
        return (AXUIElementCreateApplication(chrome.processIdentifier), window, ref)
    }

    @discardableResult
    static func run(extensionDir: URL, profile: String? = nil) async throws -> Set<String> {
        let connected: Set<String>
        cancelled = false
        let expected = ExpectedActivations.shared.begin(bundleID: bundleID, .intended)
        defer { ExpectedActivations.shared.end(expected) }
        let esc = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == 53 { MainActor.assumeIsolated { ChromeSetup.cancelled = true } }
        }
        defer { esc.map(NSEvent.removeMonitor) }
        let hostsBefore = liveHostSockets()
        let (_, window, ref) = try await openExtensionsPage(profile: profile)
        await post(.sessionStarted(ref))
        do {
            let toggle = try await wait("the Developer mode switch") {
                find(window) { str($0, kAXRoleAttribute) == "AXCheckBox" && str($0, kAXTitleAttribute) == "Developer mode" }
            }
            if (attr(toggle, kAXValueAttribute) as? Int) != 1 {
                await act(ref, toggle) { AXUIElementPerformAction(toggle, kAXPressAction as CFString) }
                guard try await poll(seconds: 3, { (attr(toggle, kAXValueAttribute) as? Int) == 1 ? true : nil }) != nil else {
                    throw Failure("Couldn't turn on Developer mode in Chrome.")
                }
            }
            let listedBefore = card(in: window) != nil  // loaded earlier: the card alone proves nothing this time
            let load = try await wait("Load unpacked") {
                find(window) { str($0, kAXRoleAttribute) == "AXButton" && str($0, kAXTitleAttribute) == "Load unpacked" }
            }
            await act(ref, load) { AXUIElementPerformAction(load, kAXPressAction as CFString) }
            let selectButton = { find(window) { str($0, kAXRoleAttribute) == "AXButton" && ["Select", "Open"].contains(str($0, kAXTitleAttribute)) } }
            let select = try await wait("the folder picker", selectButton)
            try await Task.sleep(for: .milliseconds(350))
            try PickerInput.openPathField {
                guard !cancelled, isFront else { throw Failure("Chrome setup stopped.") }
            }
            let field = try await wait("Go to Folder") { () -> AXUIElement? in
                guard let f = attr(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) as! AXUIElement?,
                      str(f, kAXIdentifierAttribute) == "PathTextField" else { return nil }
                return f
            }
            AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, extensionDir.path as CFString)
            try await Task.sleep(for: .milliseconds(250))
            try key(36)  // Return: go there
            // The Go to Folder sheet closes once the picker is in the folder.
            _ = try await poll(seconds: 3) { () -> Bool? in
                let f = attr(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) as! AXUIElement?
                return f.map { CFEqual($0, field) } == true ? nil : true
            }
            try await Task.sleep(for: .milliseconds(300))
            await act(ref, select) { AXUIElementPerformAction(select, kAXPressAction as CFString) }
            guard try await poll(seconds: 5, { selectButton() == nil ? true : nil }) != nil else {
                throw Failure("Chrome's folder picker didn't take the extension folder.")
            }
            // Loaded is not connected: wait for the extension to start the connector (a new socket that answers).
            let outcome = try await poll(seconds: 15) { () -> Result<Set<String>, Failure>? in
                let fresh = liveHostSockets().subtracting(hostsBefore)
                if !fresh.isEmpty { return .success(fresh) }
                if let error = loadError(in: window) { return .failure(Failure("Chrome couldn't load the extension: \(error)")) }
                return nil
            }
            switch outcome {
            case .success(let sockets): connected = sockets
            case .failure(let f): throw f
            case nil:
                if !listedBefore, card(in: window) == nil { throw Failure("Chrome didn't load the extension.") }
                if !BrowserBridge.installed(home: FileManager.default.homeDirectoryForCurrentUser) {
                    throw Failure("Chrome loaded the extension, but the connector isn't installed. Install it, then reload the extension.")
                }
                throw Failure("Chrome loaded the extension, but it isn't reaching \(PolicyStyle.productName). Reload it on chrome://extensions.")
            }
        } catch {
            await post(.turnEnded(conversationID: nil))
            throw error
        }
        try? await Task.sleep(for: .milliseconds(600))  // the cursor rests on the result for a beat
        await post(.turnEnded(conversationID: nil))
        return connected
    }

    // MARK: helpers

    /// A new Chrome window, in front. With a profile: `--profile-directory` (a running Chrome gets it through its process
    /// singleton; a closed one starts straight into that profile). Without: ⌘N in the profile Chrome last used.
    private static func newWindow(profile: String?) async throws -> (NSRunningApplication, AXUIElement) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { throw Failure("Chrome isn't installed.") }
        var chrome = runningChrome()
        let wasRunning = chrome != nil
        let before = chrome.map { windows(of: $0) } ?? []
        let args = profile.map { ["--profile-directory=\($0)", "--new-window"] } ?? []
        if let running = chrome {
            if !args.isEmpty {
                guard let exe = Bundle(url: url)?.executableURL else { throw Failure("Couldn't start Chrome.") }
                let p = Process()
                p.executableURL = exe
                p.arguments = args
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try p.run()  // hands the arguments to the running Chrome and exits
            }
            running.activate()
        } else {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.arguments = args
            chrome = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        }
        guard let chrome else { throw Failure("Couldn't start Chrome.") }
        _ = try await wait("Chrome in front", seconds: 15) { isFront ? true : nil }
        if args.isEmpty, wasRunning { try key(45, .maskCommand) }  // ⌘N: a window of our own, the user's stay as they were
        let window = try await wait("a new Chrome window", seconds: 15) { () -> AXUIElement? in
            let fresh = windows(of: chrome).filter { w in !before.contains { CFEqual($0, w) } }
            guard !fresh.isEmpty else { return nil }
            let focused = attr(AXUIElementCreateApplication(chrome.processIdentifier), kAXFocusedWindowAttribute) as! AXUIElement?
            return fresh.first { w in focused.map { CFEqual($0, w) } ?? false } ?? fresh.last
        }
        return (chrome, window)
    }

    private static func runningChrome() -> NSRunningApplication? {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }
        return running.first { !windows(of: $0).isEmpty } ?? running.first  // a second copy can linger without windows
    }

    private static func windows(of app: NSRunningApplication) -> [AXUIElement] {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(ax, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)  // expose web content
        return attr(ax, kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    /// The extension's card on chrome://extensions.
    private static func card(in window: AXUIElement) -> AXUIElement? {
        find(window) { str($0, kAXRoleAttribute) == "AXStaticText" && (attr($0, kAXValueAttribute) as? String) == PolicyStyle.productName }
    }

    /// Chrome's "Failed to load extension" dialog: the line under it (the manifest error), if it is showing.
    private static func loadError(in window: AXUIElement) -> String? {
        guard find(window, { str($0, kAXRoleAttribute) == "AXStaticText" && (attr($0, kAXValueAttribute) as? String)?.hasPrefix("Failed to load extension") == true }) != nil
        else { return nil }
        let error = find(window) { str($0, kAXRoleAttribute) == "AXStaticText" && (attr($0, kAXValueAttribute) as? String)?.hasPrefix("Error") == true }
        return error.flatMap { attr($0, kAXValueAttribute) as? String } ?? "Chrome reported an error."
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

    /// The connector's live sockets: one appears when an extension connects (packages/browser/src/native-host/host.ts).
    static func liveHostSockets() -> Set<String> {
        ChromeProfiles.liveHostSockets(dir: ProcessInfo.processInfo.environment["TCU_BROWSER_SOCKET_DIR"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tcu/browser/sockets").path)
    }

    /// Polls `probe` every 150 ms until it returns a value, for up to `seconds`; nil when time runs out.
    private static func poll<T>(seconds: Double, _ probe: () -> T?) async throws -> T? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if cancelled { throw Failure("Stopped with Esc.") }
            if let v = probe() { return v }
            try await Task.sleep(for: .milliseconds(150))
        }
        return nil
    }

    /// `poll`, failing with "Couldn't find <what> in Chrome." when time runs out.
    private static func wait<T>(_ what: String, seconds: Double = 8, _ probe: () -> T?) async throws -> T {
        guard let v = try await poll(seconds: seconds, probe) else { throw Failure("Couldn't find \(what) in Chrome.") }
        return v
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

/// An absolute path starts with a slash. macOS opens the path sheet for that
/// character without invoking any user-remappable keyboard shortcut.
@MainActor
enum PickerInput {
    static func openPathField(check: () throws -> Void) throws {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 44, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 44, keyDown: false) else {
            throw ChromeSetup.Failure("Couldn’t enter a path in the file picker.")
        }
        var slash: UniChar = 0x2f
        try check()
        for event in [down, up] {
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: 1, unicodeString: &slash)
            event.post(tap: .cghidEventTap)
        }
    }
}

import AppKit
import TCUOverlay

/// Opt-in, per-profile reload of the development WebExtension. Never start Firefox on a launch notification.
@MainActor
final class FirefoxReconnect: ObservableObject {
    static let shared = FirefoxReconnect()
    static let bundle = "org.mozilla.firefox"
    static let address = "about:debugging#/runtime/this-firefox"
    typealias Failure = ChromeSetup.Failure
    private let home: URL
    private var config: URL { home.appendingPathComponent(".tcu/config.json") }
    private var manifest: URL { home.appendingPathComponent("Library/Application Support/Other Mouse/firefox/manifest.json") }
    @Published private(set) var profile: String?
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    private var attempted: NSRunningApplication?
    private var cancelled = false
    private var observers: [NSObjectProtocol] = []

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.home = home
        profile = (try? ConfigFile.read(config))?["firefoxReconnectProfile"] as? String
    }

    func start() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification] {
            observers.append(center.addObserver(forName: event, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                MainActor.assumeIsolated { self?.schedule(app) }
            })
        }
    }

    func schedule(_ app: NSRunningApplication) {
        guard app.bundleIdentifier == Self.bundle, let profile, !busy, !PauseState.isPaused,
              app != attempted, AXIsProcessTrusted() else { return }
        let pid = app.processIdentifier
        Task {
            // Let Firefox restore its windows and any permanent extension connect first.
            try? await Task.sleep(for: .seconds(3))
            guard !app.isTerminated, self.profile == profile, !busy, attempted != app,
                  NSWorkspace.shared.frontmostApplication == app, !PauseState.isPaused else { return }
            attempted = app
            guard FileManager.default.fileExists(atPath: manifest.path),
                  !BrowserBridge.firefoxLive(home: home),
                  await Self.profilePath(pid) == profile, self.profile == profile, !busy else { return }
            await connect(app)
        }
    }

    // Firefox also holds a lock in the updates cache. Only the profile has prefs.js.
    static func profilePath(_ pid: pid_t) async -> String? {
        await Task.detached {
            let p = Process(), pipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            p.arguments = ["-nP", "-a", "-p", String(pid), "-Fn"]
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let dirs = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line -> String? in
                guard line.hasPrefix("n/"), line.hasSuffix("/.parentlock") else { return nil }
                let dir = URL(fileURLWithPath: String(line.dropFirst())).deletingLastPathComponent()
                return FileManager.default.fileExists(atPath: dir.appendingPathComponent("prefs.js").path) ? dir.path : nil
            }
            return dirs.count == 1 ? dirs[0] : nil
        }.value
    }

    func setEnabled(_ on: Bool) async {
        do {
            var path: String?
            if on {
                let apps = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundle)
                guard apps.count == 1, let app = apps.first, BrowserBridge.firefoxLive(home: home),
                      let dir = await Self.profilePath(app.processIdentifier), !app.isTerminated else {
                    throw Failure("Connect one running Firefox profile first.")
                }
                path = dir
                attempted = app
            }
            var root = try ConfigFile.read(config)
            ConfigFile.set(&root, ["firefoxReconnectProfile"], path)
            try ConfigFile.write(root, to: config)
            profile = path
            if !on { cancelled = true }
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func connect(_ app: NSRunningApplication) async {
        guard !busy, app.bundleIdentifier == Self.bundle else { return }
        if BrowserBridge.firefoxLive(home: home) { return }
        busy = true
        cancelled = false
        error = nil
        attempted = app
        let esc = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { MainActor.assumeIsolated { self?.cancelled = true } }
        }
        defer { esc.map(NSEvent.removeMonitor); busy = false }
        do {
            guard FileManager.default.fileExists(atPath: manifest.path), AXIsProcessTrusted() else {
                throw Failure("Prepare the add-on and enable Accessibility first.")
            }
            // openApplication can finish before Firefox owns the foreground.
            for _ in 0..<15 where !app.isActive && !app.isTerminated && !cancelled {
                try await Task.sleep(for: .milliseconds(100))
            }
            try await load(app)
        } catch { self.error = error.localizedDescription }
    }

    private func check(_ app: NSRunningApplication) throws {
        guard !cancelled, !PauseState.isPaused, !app.isTerminated, NSWorkspace.shared.frontmostApplication == app else {
            throw Failure("Firefox setup stopped. Keep Firefox in front or load the add-on manually.")
        }
    }

    private func wait<T>(_ app: NSRunningApplication, _ name: String, _ probe: () -> T?) async throws -> T {
        for _ in 0..<45 {
            try check(app)
            if let v = probe() { return v }
            try await Task.sleep(for: .milliseconds(120))
        }
        throw Failure("Couldn’t find " + name + " in Firefox.")
    }

    private func attr(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success ? v : nil
    }
    private func text(_ e: AXUIElement, _ key: String) -> String { attr(e, key) as? String ?? "" }
    private func children(_ e: AXUIElement) -> [AXUIElement] { attr(e, "AXChildren") as? [AXUIElement] ?? [] }
    private func find(_ e: AXUIElement, depth: Int = 0, web: Bool = false, _ match: (AXUIElement) -> Bool) -> AXUIElement? {
        if match(e) { return e }
        let role = text(e, "AXRole")
        guard depth < 20, (web || role != "AXWebArea"), !["AXBrowser", "AXOutline", "AXList", "AXTable"].contains(role) else { return nil }
        for child in children(e) {
            if let item = find(child, depth: depth + 1, web: web, match) { return item }
        }
        return nil
    }
    private func button(_ e: AXUIElement, _ name: String, web: Bool = false) -> AXUIElement? {
        find(e, web: web) { text($0, "AXRole") == "AXButton" &&
            (text($0, "AXTitle").hasPrefix(name) || text($0, "AXDescription").hasPrefix(name)) }
    }
    private func press(_ e: AXUIElement) throws {
        guard AXUIElementPerformAction(e, kAXPressAction as CFString) == .success else { throw Failure("Firefox didn’t accept the click.") }
    }
    private func set(_ field: AXUIElement, _ value: String) throws {
        guard AXUIElementSetAttributeValue(field, "AXValue" as CFString, value as CFString) == .success,
              text(field, "AXValue") == value else { throw Failure("Firefox didn’t accept the setup address.") }
    }
    private func key(_ app: NSRunningApplication, _ code: CGKeyCode, _ flags: CGEventFlags = []) throws {
        try check(app)
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
    }

    private func load(_ app: NSRunningApplication) async throws {
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        func window() -> AXUIElement? { attr(root, "AXFocusedWindow") as! AXUIElement? }
        func focus() -> AXUIElement? { attr(root, "AXFocusedUIElement") as! AXUIElement? }
        let (win, group) = try await wait(app, "the browser window") { () -> (AXUIElement, AXUIElement)? in
            // Querying only AXFocusedWindow can leave Gecko's accessibility tree dormant.
            let windows = children(root)
            guard let focused = window(), let w = windows.first(where: { $0 == focused }),
                  text(w, "AXRole") == "AXWindow",
                  let tabs = find(w, depth: 0, { text($0, "AXRole") == "AXTabGroup" }) else { return nil }
            return (w, tabs)
        }
        guard let add = button(group, "Open a new tab") else { throw Failure("Couldn’t find Firefox’s new tab button.") }
        let before = children(group)
        func selected(_ item: AXUIElement) -> Bool {
            text(item, "AXSubrole") == "AXTabButton" && attr(item, "AXValue") as? Int == 1
        }
        guard !BrowserBridge.firefoxLive(home: home) else { return }
        try press(add)
        let tab = try await wait(app, "a new tab") {
            children(group).first { selected($0) && !before.contains($0) }
        }
        func debugging() -> AXUIElement? {
            guard selected(tab) else { return nil }
            return find(win) { text($0, "AXRole") == "AXWebArea" && (attr($0, "AXURL") as? URL)?.absoluteString == Self.address }
        }
        defer {
            if !cancelled, window() == win, debugging() != nil, let close = button(tab, "Close tab") { try? press(close) }
        }
        let field = try await wait(app, "the address bar") {
            find(win) { text($0, "AXRole") == "AXComboBox" && attr($0, "AXFocused") as? Bool == true && text($0, "AXValue").isEmpty }
        }
        guard selected(tab) else { throw Failure("Firefox changed tabs.") }
        try set(field, Self.address)
        let go = try await wait(app, "the Go button") { button(win, "Go to the address") }
        guard selected(tab), text(field, "AXValue") == Self.address else { throw Failure("Firefox changed tabs.") }
        try press(go)
        let load = try await wait(app, "Load Temporary Add-on") {
            debugging().flatMap { button($0, "Load Temporary Add-on", web: true) }
        }
        if BrowserBridge.firefoxLive(home: home) { return }
        try press(load)
        let panel = try await wait(app, "the add-on picker") {
            window().flatMap { text($0, "AXIdentifier") == "open-panel" && text($0, "AXDescription").contains("manifest.json") ? $0 : nil }
        }
        // The open panel is visible before its file list can receive text.
        _ = try await wait(app, "the file list") {
            focus().flatMap { ["AXList", "AXOutline", "AXTable", "AXBrowser", "AXGrid"].contains(text($0, "AXRole")) ? $0 : nil }
        }
        try await Task.sleep(for: .milliseconds(250))
        guard window() == panel, attr(panel, "AXParent") as! AXUIElement? == win else {
            throw Failure("The Firefox picker changed.")
        }
        try PickerInput.openPathField { try check(app) }
        let path = try await wait(app, "Go to Folder") {
            focus().flatMap { text($0, "AXIdentifier") == "PathTextField" ? $0 : nil }
        }
        try set(path, manifest.path)
        try await Task.sleep(for: .milliseconds(350))
        guard focus() == path, text(path, "AXValue") == manifest.path else { throw Failure("The file selection changed.") }
        try key(app, 36)
        let open = try await wait(app, "the selected manifest") { () -> AXUIElement? in
            guard window() == panel, let list = focus(),
                  let rows = (attr(list, "AXSelectedChildren") ?? attr(list, "AXSelectedRows")) as? [AXUIElement],
                  rows.count == 1,
                  find(rows[0], depth: 0, { item in
                      guard let url = attr(item, "AXURL") as? URL else { return false }
                      return url.resolvingSymlinksInPath() == manifest.resolvingSymlinksInPath()
                  }) != nil else { return nil }
            return find(panel) { text($0, "AXIdentifier") == "OKButton" && attr($0, "AXEnabled") as? Bool == true }
        }
        try press(open)
        _ = try await wait(app, "the Other Mouse connection") { BrowserBridge.firefoxLive(home: home) ? true : nil }
    }
}

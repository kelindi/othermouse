import AppKit
import Combine
import SwiftUI
import TCUOverlay
import TCUProtocol
import TCUDesk

private typealias P = PolicyStyle

/// Browser setup precedes the demo. Each browser has its own optional detail page.
/// Shown on first launch, from the status menu's
/// "Set up…", at Agents from Settings' "Add to agents…", and at Permissions whenever a required permission turns off.
/// Completion is `onboarding.completed` (a version) in `~/.tcu/config.json`.
enum OnboardingStep: Int, CaseIterable, Comparable, Sendable {
    // Keep existing persisted raw values stable. Only main steps advance saved progress.
    case welcome, permissions, agents, desks, tryIt, browser, browsers, firefox
    static let main: [Self] = [.welcome, .permissions, .agents, .desks, .browsers, .tryIt]
    private static let order = main + [.browser, .firefox]
    static func < (a: Self, b: Self) -> Bool { order.firstIndex(of: a)! < order.firstIndex(of: b)! }
    var detail: Bool { self == .browser || self == .firefox }

    var name: String {
        switch self {
        case .welcome: "Welcome"; case .permissions: "Permissions"; case .agents: "Agents"
        case .desks: DeskText.settingTitle; case .tryIt: "Try it"; case .browser: "Chrome"; case .browsers: "Browsers"; case .firefox: "Firefox"
        }
    }
}

/// The rules, without UI (unit-tested).
enum Onboarding {
    /// Bump to show onboarding again to everyone after an update that needs it.
    static let version = 1

    /// Continue is enabled: Permissions needs both; the rest (the browser is optional) are always done.
    static func satisfied(_ step: OnboardingStep, permissions p: TCUPermissionsStatus, bridge: Bool) -> Bool {
        step != .permissions || (p.accessibility && p.screenRecording)
    }

    /// The steps this Mac shows, in order: Desks only where desks can be made. Chrome is a side trip, not in the list.
    static func steps(desks: Bool) -> [OnboardingStep] { OnboardingStep.main.filter { desks || $0 != .desks } }

    /// "Skip for now" shows on Permissions while it is not done.
    static func skippable(_ step: OnboardingStep) -> Bool { step == .permissions }

    /// What to show when the service starts. An agent's launch shows Permissions only when one is off. A user's launch
    /// shows everything the first time, and resumes an unfinished run (macOS's "Quit & Reopen" after the Screen
    /// Recording grant) at Permissions while one is off, else where the user had got to; Permissions when one is off later.
    static func launchStep(completed: Bool, reached: OnboardingStep = .welcome, permissions p: TCUPermissionsStatus,
                           byAgent: Bool = false) -> OnboardingStep? {
        let granted = p.accessibility && p.screenRecording
        if completed || byAgent { return granted ? nil : .permissions }
        if reached == .welcome { return .welcome }
        return granted ? max(reached, .agents) : .permissions
    }

    /// Closing the window counts as done once the user got past Permissions (a stray Esc on Welcome doesn't).
    static func completesOnClose(at step: OnboardingStep) -> Bool { step >= .agents }

    /// A grant that looks stale: the user came back from System Settings over 10 s ago and it is still off (macOS keeps
    /// the toggle on for an old signature of the app; TCC can't be read to tell).
    static func stale(granted: Bool, returnedAt: Date?, now: Date = Date()) -> Bool {
        !granted && returnedAt.map { now.timeIntervalSince($0) > 10 } == true
    }

    static func isCompleted(_ root: [String: Any]) -> Bool {
        ((root["onboarding"] as? [String: Any])?["completed"] as? Int ?? 0) >= version
    }

    static func isCompleted(at url: URL = OverlayConfig.defaultURL) -> Bool {
        (try? ConfigFile.read(url)).map(isCompleted) ?? false
    }

    /// The furthest step an unfinished run got to (`onboarding.step`).
    static func reached(at url: URL = OverlayConfig.defaultURL) -> OnboardingStep {
        let raw = ((try? ConfigFile.read(url))?["onboarding"] as? [String: Any])?["step"] as? Int
        return raw.flatMap(OnboardingStep.init(rawValue:)) ?? .welcome
    }

    static func markReached(_ step: OnboardingStep, at url: URL = OverlayConfig.defaultURL) throws {
        guard step > reached(at: url) else { return }
        var root = try ConfigFile.read(url)
        ConfigFile.set(&root, ["onboarding", "step"], step.rawValue)
        try ConfigFile.write(root, to: url)
    }

    /// Writes `onboarding.completed`, keeping every other key.
    static func markCompleted(at url: URL = OverlayConfig.defaultURL) throws {
        var root = try ConfigFile.read(url)
        ConfigFile.set(&root, ["onboarding", "completed"], version)
        try ConfigFile.write(root, to: url)
    }
}

/// One permission: its TCC service name (for `tccutil`) and System Settings pane.
enum Permission: String, CaseIterable, Sendable {
    case accessibility = "Accessibility", screenRecording = "ScreenCapture"
    var title: String { title(on: ProcessInfo.processInfo.operatingSystemVersion) }

    // Only the display name changed. Keep the TCC identifier and Settings link stable.
    func title(on version: OperatingSystemVersion) -> String {
        if self == .screenRecording { return "Screen & System Audio Recording" }
        return version.majorVersion == 27 && version.minorVersion < 3
            ? "Device Control and Data Access" : "Accessibility"
    }
    var pane: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(self == .accessibility ? "Accessibility" : "ScreenCapture")")!
    }
    func granted(_ s: TCUPermissionsStatus) -> Bool { self == .accessibility ? s.accessibility : s.screenRecording }

    /// Opens the Privacy pane with the drag card beside it. No macOS request prompt: its "Open System Settings" alert
    /// (and Deny) only adds a step, since dragging the app into the list adds and enables it.
    @MainActor func open() {
        ExpectedActivations.shared.expect(bundleID: "com.apple.systempreferences", for: 5)  // even if an agent drives it
        NSWorkspace.shared.open(pane)
        DragToSettings.shared.show(for: self) { self.granted(PermissionsWindowController.status()) }
    }
}

/// The browser bridge: the `com.othermouse.browser` native-messaging host (`othermouse install chrome`) and
/// the unpacked extension.
enum BrowserBridge {
    static let chromeDir = "Library/Application Support/Google/Chrome"
    /// Home-relative user-data roots of the Chromium browsers `install chrome` registers with (browserRoots in
    /// packages/browser/src/native-host/install.ts).
    static let roots = [
        "Google/Chrome", "Google/Chrome Beta", "Google/Chrome Canary", "Google/Chrome for Testing", "Chromium",
        "Microsoft Edge", "Microsoft Edge Beta", "Microsoft Edge Dev", "Microsoft Edge Canary",
        "BraveSoftware/Brave-Browser", "Vivaldi", "Arc/User Data",
    ].map { "Library/Application Support/\($0)" }
    /// Where `install chrome` copies the extension (Chrome's Load unpacked picker can't open an .app bundle).
    static let copiedExtension = "Library/Application Support/Other Mouse/extension"

    /// Build 16 loaded unpacked scripts from Application Support. Refresh just those scripts
    /// on upgrade, preserving the browser registration, manifest, and Firefox selector engine.
    static func upgradeBrowserScripts(home: URL, resources: URL) {
        let chrome = resources.appendingPathComponent("extension")
        let firefox = resources.appendingPathComponent("cli/node_modules/@tcu/browser/firefox")
        let folder = home.appendingPathComponent(copiedExtension).deletingLastPathComponent()
        for (source, name) in [(chrome, "extension"), (firefox, "firefox")] {
            let target = folder.appendingPathComponent(name)
            guard target.resolvingSymlinksInPath().standardizedFileURL == target.standardizedFileURL,
                  let manifest = try? Data(contentsOf: source.appendingPathComponent("manifest.json")),
                  (try? Data(contentsOf: target.appendingPathComponent("manifest.json"))) == manifest,
                  let previous = try? String(contentsOf: target.appendingPathComponent("background.js"), encoding: .utf8),
                  !previous.contains("\"cursor.js\""),
                  let cursor = try? Data(contentsOf: chrome.appendingPathComponent("cursor.js")),
                  let content = try? Data(contentsOf: source.appendingPathComponent("content.js")),
                  let background = try? Data(contentsOf: source.appendingPathComponent("background.js")) else { continue }
            do {
                // Write the loader last. An interrupted migration retries on the next launch.
                try cursor.write(to: target.appendingPathComponent("cursor.js"), options: .atomic)
                try content.write(to: target.appendingPathComponent("content.js"), options: .atomic)
                try background.write(to: target.appendingPathComponent("background.js"), options: .atomic)
            } catch {
                NSLog("Could not update Other Mouse browser scripts for \(name): \(error.localizedDescription)")
            }
        }
    }

    /// The host is registered with any of the browsers.
    static func installed(home: URL) -> Bool {
        roots.contains {
            FileManager.default.fileExists(atPath: home.appendingPathComponent("\($0)/NativeMessagingHosts/com.othermouse.browser.json").path)
        }
    }

    // An Arc/Edge registration cannot service a Chrome extension. The CLI only
    // discovers existing browser roots, so prepare Chrome's on explicit setup
    // even when the user has installed Chrome but never launched it.
    static func chromeHost(home: URL, bundleID: String) -> URL {
        home.appendingPathComponent(ChromeProfiles.userDataDir(bundleID: bundleID))
            .appendingPathComponent("NativeMessagingHosts/com.othermouse.browser.json")
    }

    static func chromeRegistered(home: URL, bundleID: String) -> Bool {
        FileManager.default.fileExists(atPath: chromeHost(home: home, bundleID: bundleID).path)
    }

    static let denied = "In Privacy & Security → Files & Folders, expand Other Mouse, turn on Google Chrome, then retry."

    static func prepareChrome(home: URL, bundleID: String) throws {
        try FileManager.default.createDirectory(at: chromeHost(home: home, bundleID: bundleID).deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
    }

    /// The profiles of the Chrome that setup drives, with the extension's state in each (empty before Chrome first ran).
    @MainActor
    static func chromeProfiles(home: URL) -> [ChromeProfiles.Profile] {
        guard let id = ChromeProfiles.extensionID(extensionDir: extensionDir(home: home)) else { return [] }
        return ChromeProfiles.scan(userData: home.appendingPathComponent(ChromeProfiles.userDataDir(bundleID: ChromeSetup.bundleID)),
                                   extensionID: id)
    }

    static func firefoxLive(home: URL) -> Bool {
        let dir = ProcessInfo.processInfo.environment["TCU_BROWSER_SOCKET_DIR"] ?? home.appendingPathComponent(".tcu/browser/sockets").path
        return !ChromeProfiles.liveHostSockets(dir: dir, firefox: true).isEmpty
    }

    static func chromeSummary(bridge: Bool, profiles: [ChromeProfiles.Profile]) -> (connected: Bool, text: String) {
        let on = profiles.filter { $0.state == .on }.map(\.name)
        guard let first = on.first else {
            return (false, profiles.contains { $0.state == .off } ? "Turned off in Chrome" : "Use your signed-in Chrome")
        }
        guard bridge else { return (false, "Connector missing") }
        let more = on.count == 2 ? " and \(on[1])" : on.count > 2 ? " and \(on.count - 1) more" : ""
        let of = on.count < profiles.count ? " · \(on.count) of \(profiles.count) profiles" : ""  // a change in any profile shows
        return (true, "Connected in \(first)\(more)\(of)")
    }

    static func chromeInstalled(home: URL, apps: Harness.AppLookup) -> Bool {
        apps("com.google.Chrome") != nil || FileManager.default.fileExists(atPath: home.appendingPathComponent(chromeDir).path)
    }

    /// The copy `install chrome` made, else the bundled `Contents/Resources/extension`, else the checkout's
    /// packages/browser/extension (dev builds).
    static func extensionDir(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                             resources: URL? = Bundle.main.resourceURL) -> URL {
        let copied = home.appendingPathComponent(copiedExtension)
        if FileManager.default.fileExists(atPath: copied.appendingPathComponent("manifest.json").path) { return copied }
        if let r = resources?.appendingPathComponent("extension"), FileManager.default.fileExists(atPath: r.path) { return r }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../packages/browser/extension").standardized
    }
}

enum TestDriveState: Equatable { case idle, running, done, failed(String) }

@MainActor
final class OnboardingModel: ObservableObject {
    @Published var step = OnboardingStep.welcome
    /// Permissions and agents: the same model (and views) as the permissions window.
    let perms = PermissionsModel()
    private var permissionChanges: AnyCancellable?

    init() {
        // The footer and pages observe this model. SwiftUI doesn't propagate
        // changes from its nested PermissionsModel on its own.
        permissionChanges = perms.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }
    @Published var stale: Set<Permission> = []
    @Published var bridge = false
    @Published var chrome = false
    @Published var bridgeBusy = false
    @Published var bridgeError: String?
    /// Chrome's profiles and the extension in each, from Chrome's own files.
    // A fresh Chrome install can connect before its profile metadata is readable.
    private var unnamedChromeSockets: Set<String> = []
    static func fallbackProfile(setup: Set<String>, live: Set<String>) -> ChromeProfiles.Profile {
        .init(directory: "", name: "Chrome", state: setup.isDisjoint(with: live) ? .missing : .on)
    }

    @Published var firefoxConnected = false
    @Published var firefoxBusy = false
    @Published var firefoxError: String?
    var chromeReady: Bool { bridge && chromeProfiles.contains { $0.state == .on } }
    var firefoxManifest: URL { perms.home.appendingPathComponent("Library/Application Support/Other Mouse/firefox/manifest.json") }
    func setupFirefox(manual: Bool, reconnect: Bool = false) {
        let cli = Harness.CLI.bundled.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? Harness.CLI(cli: $0) : nil } ?? perms.cli
        guard let cli, perms.blocked == nil, !firefoxBusy else { return }
        firefoxBusy = true
        firefoxError = nil
        Task {
            defer { firefoxBusy = false; refresh() }
            firefoxError = await cli.run(["install", "firefox", "--write", perms.home.path])
            guard firefoxError == nil, step == .firefox else { return }
            if manual {
                NSWorkspace.shared.activateFileViewerSelecting([firefoxManifest])
                return
            }
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: FirefoxReconnect.bundle) else { return }
            do {
                let app = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
                let bridge = FirefoxReconnect.shared
                await bridge.connect(app)
                if reconnect && bridge.error == nil { await bridge.setEnabled(true) }
            } catch { firefoxError = error.localizedDescription }
        }
    }

    @Published var chromeProfiles: [ChromeProfiles.Profile] = []
    /// "Set Up": the profile Other Mouse is setting up right now ("" when Chrome has no profiles yet), which installs
    /// the connector and loads the extension itself (ChromeSetup).
    @Published var chromeSettingUp: String?
    /// The last setup's failure.
    @Published var chromeFailure: String?
    /// Profiles just set up that Chrome's files don't show yet (Chrome saves them a few seconds late): shown as
    /// connected until Chrome next saves that profile's Secure Preferences, whatever it saves (a quick removal included), or
    /// for 15 s at most. Keyed by profile folder: when, and the preferences' modification date at that moment.
    var chromeJustConnected: [String: (at: Date, saved: Date?)] = [:]
    @Published var showManualChrome = false
    @Published var drive = TestDriveState.idle
    /// The last step's "Open at login" checkbox, applied when onboarding completes.
    @Published var openAtLogin = true
    /// The Desks step's switch (`desks.enabled`), written when the user continues from that step (so the test drive
    /// after it already uses a desk). On for a first run.
    @Published var desks = true
    /// This Mac can make desks (the UI demo always shows the step); without that the step is left out.
    var desksAvailable: Bool { still || DeskManager.shared.available }
    var steps: [OnboardingStep] { Onboarding.steps(desks: desksAvailable) }
    var storeDesks: (Bool) -> Void = { _ in }
    /// Browser setup opened from Settings or the menu.
    @Published var standalone = false
    /// The furthest step, kept so a relaunch resumes there.
    var onStep: (OnboardingStep) -> Void = { _ in }
    /// When the user came back to this window after opening a permission's pane.
    var returnedAt: [Permission: Date] = [:]
    private var opened: Set<Permission> = []
    /// UI demo: fixed statuses, no transitions.
    var statusOverride: TCUPermissionsStatus?
    var still = false
    var close: () -> Void = {}
    var finish: () -> Void = {}

    var status: TCUPermissionsStatus {
        TCUPermissionsStatus(accessibility: perms.accessibility, screenRecording: perms.screenRecording)
    }
    var satisfied: Bool { Onboarding.satisfied(step, permissions: status, bridge: bridge) }
    var motion: Animation? {
        still || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeOut(duration: 0.18)
    }

    func refresh() {
        if step == .browsers || step == .firefox {
            let live = BrowserBridge.firefoxLive(home: perms.home)
            if firefoxConnected != live { firefoxConnected = live }
        }
        let s = statusOverride ?? PermissionsWindowController.status()
        if perms.accessibility != s.accessibility { perms.accessibility = s.accessibility }
        if perms.screenRecording != s.screenRecording { perms.screenRecording = s.screenRecording }
        perms.refreshAgents()
        let c = BrowserBridge.chromeInstalled(home: perms.home, apps: perms.apps)
        let b = c ? BrowserBridge.chromeRegistered(home: perms.home, bundleID: ChromeSetup.bundleID)
                  : BrowserBridge.installed(home: perms.home)
        if bridge != b { bridge = b }
        if chrome != c { chrome = c }
        var profiles = BrowserBridge.chromeProfiles(home: perms.home)
        chromeJustConnected = chromeJustConnected.filter { dir, mark in
            Date().timeIntervalSince(mark.at) < 15 && chromePrefsSaved(dir) == mark.saved
        }
        for i in profiles.indices where chromeJustConnected[profiles[i].directory] != nil { profiles[i].state = .on }
        if profiles.isEmpty, b, !unnamedChromeSockets.isEmpty, step == .browser || step == .browsers {
            let row = Self.fallbackProfile(setup: unnamedChromeSockets, live: ChromeSetup.liveHostSockets())
            if row.state == .on { profiles = [row] } else { unnamedChromeSockets.removeAll() }
        }
        if chromeProfiles != profiles {
            chromeLog.info("Chrome page: \(profiles.map { "\($0.name)=\($0.state)" }.joined(separator: " "), privacy: .public)")
            chromeProfiles = profiles
        }
        let st = Set(Permission.allCases.filter { Onboarding.stale(granted: $0.granted(s), returnedAt: returnedAt[$0]) })
        if stale != st { stale = st }
    }

    func go(_ to: OnboardingStep) {
        guard to != step else { return }
        let forward = to > step
        step = to
        if forward && !standalone && !to.detail { onStep(to) }
    }

    func next() {
        switch step {
        case .tryIt: finish()
        case .browser, .firefox: visit(.browsers)
        case .browsers where standalone: close()
        default:
            if step == .desks { storeDesks(desks) }
            if let i = steps.firstIndex(of: step), i + 1 < steps.count { go(steps[i + 1]) }
        }
    }

    func back() {
        if step.detail { visit(.browsers) } else if let i = steps.firstIndex(of: step), i > 0 { go(steps[i - 1]) }
    }

    /// Browser details do not advance saved progress.
    func visit(_ to: OnboardingStep) {
        step = to
    }

    func open(_ p: Permission) {
        opened.insert(p)
        returnedAt[p] = nil
        p.open()
    }

    /// The window became key again: back from System Settings for every pane opened since.
    func returned() {
        DragToSettings.shared.hide()
        for p in opened where returnedAt[p] == nil { returnedAt[p] = Date() }
        opened = []
    }

    /// The stale-grant fix: forget the app's entry for `p` and open the pane again to drag it back in.
    func reset(_ p: Permission) {
        let id = Bundle.main.bundleIdentifier ?? "com.othermouse.app"
        let t = Process()
        t.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        t.arguments = ["reset", p.rawValue, id]
        do { try t.run() } catch { open(p); return }
        t.waitUntilExit()
        stale.remove(p)
        open(p)
    }

    private func registerBridge(_ cli: Harness.CLI, home: URL) async -> String? {
        let target = chrome
        if target {
            do { try BrowserBridge.prepareChrome(home: home, bundleID: ChromeSetup.bundleID) }
            catch CocoaError.fileWriteNoPermission { return BrowserBridge.denied }
            catch { return error.localizedDescription }
        }
        if let error = await cli.run(["install", "chrome", "--write", home.path]) {
            if error.contains("EPERM") || error.contains("EACCES") { return BrowserBridge.denied }
            return error
        }
        if target && !BrowserBridge.chromeRegistered(home: home, bundleID: ChromeSetup.bundleID) {
            return "Chrome connector missing. Open Chrome once and try again."
        }
        return nil
    }

    func installBridge() {
        guard let cli = perms.cli, !bridgeBusy, perms.blocked == nil else { return }
        bridgeBusy = true
        bridgeError = nil
        let home = perms.home
        Task {
            bridgeError = await registerBridge(cli, home: home)
            bridgeBusy = false
            refresh()
        }
    }

    func openExtensions() {
        Task { _ = try? await ChromeSetup.openExtensionsPage() }
    }

    /// Sets up `profile` (a profile folder; nil: the one Chrome opens, when it has no profiles yet).
    func setUpChrome(_ profile: String?) {
        guard status.accessibility, !bridgeBusy, chromeSettingUp == nil, let cli = perms.cli, perms.blocked == nil else { return }
        chromeSettingUp = profile ?? ""
        chromeFailure = nil
        bridgeError = nil
        let home = perms.home
        Task {
            defer {
                chromeSettingUp = nil
                NSApp.activate()  // back to this window
            }
            if !bridge, let error = await registerBridge(cli, home: home) {
                chromeFailure = error
                showManualChrome = true
                return
            }
            refresh()
            do {
                let sockets = try await ChromeSetup.run(extensionDir: BrowserBridge.extensionDir(home: home), profile: profile)
                if profile == nil { unnamedChromeSockets = sockets }
                showManualChrome = false
                refresh()
                if let profile, chromeProfiles.first(where: { $0.directory == profile })?.state != .on {
                    chromeJustConnected[profile] = (Date(), chromePrefsSaved(profile))
                    refresh()
                }
            } catch {
                chromeFailure = error.localizedDescription
                showManualChrome = true
            }
        }
    }

    /// When Chrome last saved `profile`'s Secure Preferences, where it records an unpacked extension (plain Preferences
    /// changes all the time for unrelated reasons).
    private func chromePrefsSaved(_ profile: String) -> Date? {
        let file = perms.home.appendingPathComponent(ChromeProfiles.userDataDir(bundleID: ChromeSetup.bundleID))
            .appendingPathComponent("\(profile)/Secure Preferences")
        return try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    func revealExtension() {
        ExpectedActivations.shared.expect(bundleID: "com.apple.finder", for: 5)
        NSWorkspace.shared.activateFileViewerSelecting([BrowserBridge.extensionDir(home: perms.home)])
    }

    func testDrive() {
        guard drive != .running else { return }
        drive = .running
        Task {
            do {
                await TestDrive.bringForward(beside: OnboardingWindowController.shared.frame)
                try await TestDrive.run()
                withAnimation(motion) { drive = .done }
            } catch {
                let e = error as? ServiceError
                drive = .failed(e?.code == .userStoppedSession
                    ? (PauseState.isPaused ? "Paused. \(Pause.hotKeyLabel) again resumes it." : "Stopped.")
                    : e?.message ?? error.localizedDescription)
            }
        }
    }
}

@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    static let shared = OnboardingWindowController()
    let model = OnboardingModel()
    private var window: NSWindow?
    var frame: NSRect? { window?.frame }
    private var timer: Timer?
    /// Both permissions were on at the last check (the watch shows Permissions when that turns off).
    private var wasGranted = false
    /// Where completion is kept (the UI demo points it at a throwaway file).
    var configURL = OverlayConfig.defaultURL

    var isOpen: Bool { window?.isVisible == true }
    var currentWindow: NSWindow? { window }

    /// `activate`: false when an agent or a permission change brings it up, so it never takes focus from what the user is
    /// typing in (it comes to the front without becoming key).
    func show(step: OnboardingStep = .welcome, activate: Bool = true, standalone: Bool = false) {
        if window == nil { build() }
        if !isOpen {
            model.standalone = standalone
            model.step = step == .desks && !model.desksAvailable ? .browsers : step  // a resume on a Mac without desks
            model.drive = .idle
            model.openAtLogin = Onboarding.isCompleted(at: configURL) ? LoginItem.isEnabled : true
            model.desks = Onboarding.isCompleted(at: configURL) ? TCUConfig.load(from: configURL).desksEnabled : true
            let url = configURL
            model.storeDesks = { on in try? DeskChoice.store(on, at: url) }
            window?.center()
        } else { model.go(step) }
        model.refresh()
        SettingsWindowController.shared.installMainMenu()
        window?.orderFrontRegardless()
        if activate {
            window?.makeKeyAndOrderFront(nil)
            AppFront.show()
        } else {
            NSApp.setActivationPolicy(.regular)
        }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { OnboardingWindowController.shared.model.refresh() }
        }
    }

    func build() {
        model.close = { [weak self] in self?.window?.performClose(nil) }
        model.finish = { [weak self] in
            guard let self else { return }
            self.complete()
            self.window?.close()
        }
        model.onStep = { [weak self] in guard let self else { return }; try? Onboarding.markReached($0, at: self.configURL) }
        let host = NSHostingView(rootView: OnboardingView(model: model))
        host.safeAreaRegions = []  // StepDots reserves space for the transparent title bar.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: OnboardingView.width, height: OnboardingView.height),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Set Up \(P.productName)"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = Brand.paperColor
        window.contentView = host
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.delegate = self
        self.window = window
    }

    /// At service start: the whole flow the first time, Permissions when one is off; then a watch that shows Permissions
    /// whenever a granted permission turns off (e.g. an update changed the app's signature).
    func start() {
        let s = PermissionsWindowController.status()
        wasGranted = s.accessibility && s.screenRecording
        if let step = Onboarding.launchStep(completed: Onboarding.isCompleted(at: configURL), reached: Onboarding.reached(at: configURL),
                                            permissions: s, byAgent: AppLaunch.byAgent) {
            show(step: step, activate: !AppLaunch.byAgent)
        }
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            MainActor.assumeIsolated { OnboardingWindowController.shared.watch() }
        }
    }

    private func watch() {
        let s = PermissionsWindowController.status(), granted = s.accessibility && s.screenRecording
        defer { wasGranted = granted }
        if wasGranted && !granted && !PermissionsWindowController.shared.isOpen { show(step: .permissions, activate: false) }
    }

    /// Done, or closed past Permissions: onboarding is complete and "Open at login" applies.
    private func complete() {
        try? Onboarding.markCompleted(at: configURL)
        if configURL == OverlayConfig.defaultURL { LoginItem.set(model.openAtLogin) }  // never from the UI demo's fake home
    }

    func windowDidBecomeKey(_ notification: Notification) {
        model.returned()
        model.refresh()
    }

    func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        if !model.standalone && Onboarding.completesOnClose(at: model.step) && !Onboarding.isCompleted(at: configURL) { complete() }
        if !SettingsWindowController.shared.isOpen { NSApp.setActivationPolicy(.accessory) }
    }
}

// MARK: - Views

struct OnboardingView: View {
    static let width: CGFloat = 440
    static let height: CGFloat = 500
    @ObservedObject var model: OnboardingModel

    var body: some View {
        VStack(spacing: 0) {
            StepDots(step: model.step, steps: model.steps)
                .opacity(model.standalone ? 0 : 1)
                .frame(height: 28)  // in the transparent title bar, beside the close button
            page(model.step)
                .id(model.step)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .clipped()
            .padding(.bottom, 12)
            footer
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 22)
        .frame(width: Self.width, height: Self.height)
        .background(P.paper)
        .font(P.text(13))
        .foregroundStyle(P.ink)
        .background {
            Button("Close") { if model.drive != .running { model.close() } }  // Esc (not mid-drive)
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func page(_ step: OnboardingStep) -> some View {
        switch step {
        case .welcome: WelcomePage(still: model.motion == nil)
        case .permissions: PermissionsPage(model: model)
        case .agents: AgentsPage(model: model)
        case .desks: DesksPage(model: model)
        case .tryIt: TryPage(model: model)
        case .browsers: BrowsersPage(model: model)
        case .firefox: FirefoxPage(model: model)
        case .browser: BrowserPage(model: model)
        }
    }

    private var footer: some View {
        let step = model.step
        let skip = step == .browsers && !model.chromeReady && !model.firefoxConnected
        let title = step.detail ? "Back to Browsers" : step == .welcome ? "Get Started"
            : step == .tryIt || model.standalone ? "Done" : skip ? "Skip for Now" : "Continue"
        return HStack(spacing: 14) {
            if step != .welcome && !model.standalone && !step.detail {
                Button("Back", action: model.back)
                    .buttonStyle(.plain)
                    .foregroundStyle(P.soft)
            }
            Spacer()
            if Onboarding.skippable(step) && !model.satisfied {
                Button("Skip", action: model.next)
                    .buttonStyle(.plain)
                    .foregroundStyle(P.soft)
            }
            if skip && !model.standalone {
                Button(title, action: model.next).buttonStyle(.bordered).controlSize(.large)
            } else {
                Button(title, action: model.next)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.satisfied || model.chromeSettingUp != nil || model.firefoxBusy)
            }
        }
        .font(P.text(13))
        .frame(height: 44)
    }
}

/// One small dot per main step: done in soft grey, the current one in ink, the rest hairline grey. Chrome counts as Try it.
struct StepDots: View {
    let step: OnboardingStep
    var steps = OnboardingStep.main

    var body: some View {
        let at = step.detail ? .browsers : step
        HStack(spacing: 7) {
            ForEach(steps, id: \.self) { s in
                Circle()
                    .fill(s == at ? P.ink : s < at ? P.soft : P.rule)
                    .frame(width: 5, height: 5)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \((steps.firstIndex(of: at) ?? 0) + 1) of \(steps.count), \(step.name)")
    }
}

/// A step's title in the display serif and, when it earns one, a soft line under it.
private struct Heading: View {
    let title: String
    var line: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            P.Display(title, size: 30, anchor: .leading)
            if let line {
                Text(line)
                    .font(P.text(12.5))
                    .foregroundStyle(P.soft)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 14)
        .padding(.bottom, 22)
    }
}

/// The website's hero in small: "othermouse" spelled in pointers that turn toward your mouse and a wandering agent's.
private struct WelcomePage: View {
    let still: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack {
                WelcomeField(still: still)
                Text("Your agents get a mouse of their own.")
                    .font(P.text(13))
                    .foregroundStyle(P.soft)
                    .padding(.horizontal, 10)
                    .background(P.paper)
                    .position(x: geo.size.width / 2, y: geo.size.height * FieldSim.taglineY)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(P.productName). Your agents get a mouse of their own.")
    }
}

private struct PermissionsPage: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }
        }
    }

    private var content: some View {
        let ready = model.status.accessibility && model.status.screenRecording
        return VStack(alignment: .leading, spacing: 0) {
            Heading(title: "Permissions", line: ready
                ? "\(P.productName) can now see and control your apps."
                : "Turn on \(P.productName) in each of these settings.")
            VStack(spacing: 0) {
                ForEach(Permission.allCases, id: \.self) { p in
                    PermissionLine(permission: p, granted: p.granted(model.status)) { model.open(p) }
                    if model.stale.contains(p) { StaleHint(permission: p) { model.reset(p) } }
                }
            }
            .overlay(alignment: .bottom) { Hairline() }
            if !ready {
                VStack(alignment: .leading, spacing: 5) {
                    Text("If \(P.productName) isn’t listed").font(P.text(13, .semibold))
                    Text("In System Settings → Privacy & Security, open the setting above. Drag the icon from the guide into the list, or click + and select \(P.productName) in Applications.")
                    if !model.status.screenRecording {
                        Text("If macOS asks, choose Quit & Reopen.").padding(.top, 4)
                    }
                }
                .font(P.text(12)).foregroundStyle(P.soft)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 22)
            }
        }
    }
}

/// Under a permission that stays off after the user turned it on: the remove-and-add-again fix, or a reset.
private struct StaleHint: View {
    let permission: Permission
    let reset: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("Still off? Remove \(P.productName) from the list, then add it again.")
                .font(P.text(11.5)).foregroundStyle(P.soft)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Reset", action: reset)
                .buttonStyle(.bordered).controlSize(.small)
                .accessibilityLabel("Reset \(permission.title) for \(P.productName) and ask again")
        }
        .padding(.leading, 33)
        .padding(.bottom, 10)
        .transition(.opacity)
    }
}

private struct AgentsPage: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        VStack(spacing: 0) {
            Heading(title: "Agents", line: "Add \(P.productName) to the agents you use.")
            ScrollView {
                AgentsSection(model: model.perms)
                    .padding(.bottom, 16)
            }
            .scrollIndicators(.never)  // a scroller would sit on the buttons; the fade says there's more
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 20)
                }
            }
            if model.perms.agents.values.contains(.added) {
                Text("Agents pick it up in their next session.")
                    .font(P.text(11.5)).foregroundStyle(P.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Desks, explained: a small screen that shows where an agent's app goes with the switch on and off, three plain
/// lines, and the switch.
private struct DesksPage: View {
    @ObservedObject var model: OnboardingModel
    @State private var state = AgentState.acting

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Heading(title: DeskText.settingTitle, line: DeskText.onboardingLine)
            Stage(config: OverlayConfig(), state: $state, pinned: nil, topic: .desks, still: model.still, desks: model.desks)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(DeskText.onboardingPoints, id: \.self) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle().fill(P.muted).frame(width: 3, height: 3).offset(y: -3).accessibilityHidden(true)
                        Text(line).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .font(P.text(12.5)).foregroundStyle(P.soft)
            .opacity(model.desks ? 1 : 0.4)
            .padding(.top, 14)
            Spacer(minLength: 12)
            Toggle(DeskText.onboardingTitle, isOn: $model.desks.animation(model.motion))
                .toggleStyle(.checkbox)
            Text(model.desks ? " " : DeskText.settingOff)
                .font(P.text(11.5)).foregroundStyle(P.muted)
                .padding(.leading, 20).padding(.top, 2)
        }
    }
}

private struct TryPage: View {
    @ObservedObject var model: OnboardingModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let ready = model.status.accessibility && model.status.screenRecording
        VStack(spacing: 0) {
            if model.drive == .done {
                Heading(title: "Ready", line: "Ask an agent to use any app on your Mac.")
                P.mark(.observing, side: 56, onDark: scheme == .dark).accessibilityHidden(true)
                    .padding(.top, 30)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            } else {
                Heading(title: "Try it", line: "Watch \(P.productName) use Calculator.")
                VStack(alignment: .leading, spacing: 18) {
                    P.mark(model.drive == .running ? .observing : .acting, side: 56, onDark: scheme == .dark).accessibilityHidden(true)
                    Group {
                        if model.drive == .running {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Using Calculator…").foregroundStyle(P.soft)
                            }
                        } else {
                            Button(model.drive == .idle ? "Start" : "Try Again", action: model.testDrive)
                                .buttonStyle(.bordered).controlSize(.large)
                                .disabled(!ready)
                        }
                    }
                    .frame(height: 32)
                    Group {
                        if case .failed(let e) = model.drive {
                            Text(e).foregroundStyle(P.red)
                        } else if !ready {
                            Text("Allow both permissions first.")
                        } else if model.drive == .running {
                            Text("Press \(Pause.hotKeyLabel) to pause it.")
                        } else {
                            Text(" ")
                        }
                    }
                    .font(P.text(11.5)).foregroundStyle(P.muted)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 30)
            }
            Spacer(minLength: 0)
            HStack {
                Toggle("Open at login", isOn: $model.openAtLogin)
                    .toggleStyle(.checkbox)
                Spacer()
            }
            .font(P.text(12)).foregroundStyle(P.soft)
        }
    }
}

private struct BrowserPage: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        VStack(spacing: 0) {
            Heading(title: "Chrome", line: "Optional. Agents can then use the Chrome you're signed in to.")
            auto
                .padding(.top, model.showManualChrome ? 14 : 30)
            if model.showManualChrome {
                manual.padding(.top, 14).transition(.opacity)
            } else {
                Spacer(minLength: 0)
                Button("Do it myself") { model.showManualChrome = true }
                    .buttonStyle(.plain)
                    .font(P.text(12)).foregroundStyle(P.soft)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Other Mouse does it, one profile at a time: the main path.
    private var auto: some View {
        let rows = model.chromeProfiles.isEmpty
            ? [ChromeProfiles.Profile(directory: "", name: "Chrome", state: .missing)] : model.chromeProfiles
        let visible = CGFloat(min(rows.count, model.showManualChrome ? 2 : 5))
        return VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(spacing: 0) { ForEach(rows) { ProfileRow(model: model, profile: $0) } }
            }
            .scrollDisabled(rows.count <= Int(visible))
            .frame(height: visible * ProfileRow.height)
            .overlay(alignment: .bottom) { Hairline() }
            Group {
                if let failure = model.chromeFailure {
                    Text(failure).foregroundStyle(P.red)
                } else if model.chromeSettingUp != nil {
                    Text("Hands off the keyboard for a few seconds. Esc stops it.").foregroundStyle(P.soft)
                } else if !model.chrome {
                    Text("Chrome isn't installed.").foregroundStyle(P.soft)
                } else if !model.status.accessibility {
                    Text("Automatic setup needs \(Permission.accessibility.title).").foregroundStyle(P.soft)
                } else {
                    Text("Set Up opens a window in that profile and clicks through Chrome for you.").foregroundStyle(P.soft)
                }
            }
            .font(P.text(11.5))
            .lineLimit(2).multilineTextAlignment(.leading)
            .padding(.top, 10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The same, by hand.
    private var manual: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                Instruction(n: 1, text: "Install the connector") {
                    if model.bridgeBusy {
                        ProgressView().controlSize(.small)
                    } else if model.bridge {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(P.granted)
                            .accessibilityLabel("Installed")
                    } else {
                        Button("Install", action: model.installBridge)
                            .buttonStyle(.bordered)
                            .disabled(model.perms.cli == nil || model.perms.blocked != nil || model.chromeSettingUp != nil)
                    }
                }
                Instruction(n: 2, text: "Turn on Developer mode") {
                    Button("Open", action: model.openExtensions)
                        .buttonStyle(.bordered)
                        .disabled(!model.chrome)
                        .accessibilityLabel("Open chrome://extensions in Google Chrome")
                }
                Instruction(n: 3, text: "Click Load unpacked and choose the extension folder") {
                    Button("Reveal", action: model.revealExtension)
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Reveal the extension folder in Finder")
                }
            }
            .overlay(alignment: .bottom) { Hairline() }
            Group {
                if let e = model.bridgeError {
                    Text(e).foregroundStyle(P.red).lineLimit(2).fixedSize(horizontal: false, vertical: true).help(e)
                } else if let blocked = model.perms.blocked, !model.bridge {
                    Text(blocked)
                } else if !model.chrome {
                    Text("Chrome isn't installed. Other Chromium browsers work the same way.")
                } else if model.perms.cli == nil {
                    Text("The command-line tool is missing. Reinstall \(P.productName).")
                } else {
                    Text("Repeat 2 and 3 in each Chrome profile you want agents to use.")
                }
            }
            .font(P.text(11.5)).foregroundStyle(P.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 10)
        }
    }
}

/// One Chrome profile: its name, then Connected, a spinner while it is being set up, or Set Up.
private struct ProfileRow: View {
    static let height: CGFloat = 44
    @ObservedObject var model: OnboardingModel
    let profile: ChromeProfiles.Profile

    var body: some View {
        HStack(spacing: 11) {
            Text(profile.name).font(P.text(13)).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing.font(P.text(12)).controlSize(.small).fixedSize()
        }
        .frame(height: Self.height)
        .overlay(alignment: .top) { Hairline() }
    }

    @ViewBuilder private var trailing: some View {
        let ready = model.status.accessibility && !model.bridgeBusy && model.chrome && model.perms.cli != nil && model.perms.blocked == nil && model.chromeSettingUp == nil
        if model.chromeSettingUp == profile.directory {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Setting up…").foregroundStyle(P.soft)
            }
        } else if profile.state == .on && model.bridge {
            HStack(spacing: 5) {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold))
                Text("Connected")
            }
            .foregroundStyle(P.granted)
        } else {
            HStack(spacing: 10) {
                if profile.state == .off { Text("Turned off in Chrome").foregroundStyle(P.soft) }
                Button("Set Up") { model.setUpChrome(profile.directory.isEmpty ? nil : profile.directory) }
                    .buttonStyle(.bordered)
                    .disabled(!ready)
                    .accessibilityLabel("Set up \(profile.name)")
            }
        }
    }
}

/// A numbered step with one small control.
private struct Instruction<Trailing: View>: View {
    let n: Int
    let text: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 11) {
            Text("\(n)").font(P.mono(11)).foregroundStyle(P.muted).frame(width: 22)
            Text(text).font(P.text(13)).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
            trailing().controlSize(.small).fixedSize()
        }
        .frame(minHeight: 44)
        .overlay(alignment: .top) { Hairline() }
    }
}

private struct BrowsersPage: View {
    @ObservedObject var model: OnboardingModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Heading(title: "Connect your browsers", line: "Let agents use your open tabs and sites you’re signed in to. Connect one or both browsers.")
                .padding(.bottom, 6)
            browser("Chrome", id: "com.google.Chrome", ready: model.chromeReady, step: .browser,
                    detail: "Choose a Chrome profile.")
            browser("Firefox", id: "org.mozilla.firefox", ready: model.firefoxConnected, step: .firefox,
                    detail: "Experimental add-on.")
            Text("You can always set this up in Settings → Agents.")
                .font(P.text(12)).foregroundStyle(P.soft)
        }
    }

    private func browser(_ name: String, id: String, ready: Bool, step: OnboardingStep, detail: String) -> some View {
        HStack(spacing: 12) {
            Group {
                if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable()
                } else {
                    Image(systemName: "globe").resizable().padding(5)
                }
            }.frame(width: 44, height: 44).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(name).font(P.text(15).weight(.semibold))
                if ready {
                    Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Text(detail).font(P.text(12)).foregroundStyle(P.soft).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Button(ready ? "Manage…" : "Set Up " + name) { model.visit(step) }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
        }
        .padding(14).frame(maxWidth: .infinity, minHeight: 94)
        .background(P.ink.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct FirefoxPage: View {
    @ObservedObject var model: OnboardingModel
    @ObservedObject private var bridge = FirefoxReconnect.shared
    @State private var manual = false
    @State private var remember = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Heading(title: "Firefox", line: "Experimental. Agents can read tab URLs and page content in your current Firefox profile.")
            if model.firefoxConnected {
                Label("Firefox is connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: FirefoxReconnect.bundle) == nil {
                Link("Get Firefox", destination: URL(string: "https://www.mozilla.org/firefox/new/")!)
            } else {
                if model.firefoxConnected || bridge.profile != nil {
                    Toggle("Reconnect when Firefox restarts", isOn: Binding(
                        get: { bridge.profile != nil }, set: { on in Task { await bridge.setEnabled(on) } }))
                } else if !manual && model.status.accessibility {
                    Toggle("Reconnect when Firefox restarts", isOn: $remember)
                }
                if manual && !model.firefoxConnected {
                    Button("Reveal Add-on in Finder") { model.setupFirefox(manual: true) }
                        .disabled(model.firefoxBusy || model.perms.cli == nil || model.perms.blocked != nil)
                    Text("Paste this address into Firefox, then click “Load Temporary Add-on…” and choose the manifest.json shown in Finder.")
                    HStack {
                        Text(FirefoxReconnect.address).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(FirefoxReconnect.address, forType: .string)
                        }
                    }
                } else {
                    Text("Firefox removes temporary add-ons when it quits. Other Mouse can open a setup tab and load the add-on again when this profile comes to the front. Press Esc to stop.")
                        .foregroundStyle(P.soft).fixedSize(horizontal: false, vertical: true)
                    if !model.firefoxConnected {
                        Button(model.firefoxBusy || bridge.busy ? "Connecting…" : "Connect Firefox") {
                            model.setupFirefox(manual: false, reconnect: remember && bridge.profile == nil)
                        }.buttonStyle(.borderedProminent)
                            .disabled(model.firefoxBusy || bridge.busy || !model.status.accessibility || model.perms.cli == nil || model.perms.blocked != nil)
                        if !model.status.accessibility { Text("Enable Accessibility for automatic setup.").foregroundStyle(P.soft) }
                    }
                }
                if let issue = model.firefoxError ?? bridge.error {
                    Text(issue).foregroundStyle(P.red).lineLimit(3)
                } else if model.perms.cli == nil || model.perms.blocked != nil {
                    Text("Open Other Mouse from Applications to set up the connector.").foregroundStyle(P.soft)
                }
                if !model.firefoxConnected {
                    Button(manual ? "Use automatic setup" : "Set up manually…") { manual.toggle() }
                        .buttonStyle(.plain).foregroundStyle(P.soft)
                }
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
}

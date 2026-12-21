import AppKit
import SwiftUI
import TCUOverlay
import UniformTypeIdentifiers
import TCUProtocol
import TCUDesk

/// Settings window: two pages — Cursor (a live preview, the cursor, its color, presence and live viewer rows) and Agents
/// (add Other Mouse to each agent, connect Chrome) — and a one-line footer. Everything else stays in `~/.tcu/config.json`.
/// Opened from the status menu (⌘,), `tcu settings` (`TCUShowSettingsRequest`) or `TCUService --settings`.
/// While it is open the app is a regular app (Dock, ⌘-Tab, menu bar); closing it returns to accessory.
@MainActor
public final class SettingsWindowController: NSObject, NSWindowDelegate {
    public static let shared = SettingsWindowController()

    let model = SettingsModel()
    private var window: NSWindow?
    /// While the window is open: the Chrome row follows Chrome's files as Chrome writes them.
    private var chromeWatcher: ChromeFilesWatcher?

    public var isOpen: Bool { window?.isVisible == true }

    func show(page: SettingsPage) {
        model.page = page
        show()
    }

    public func show() {
        let first = window == nil
        if first { build() }
        model.reload()
        if chromeWatcher == nil {
            let model = model
            chromeWatcher = ChromeFilesWatcher(userData: model.perms.home.appendingPathComponent(ChromeProfiles.userDataDir(bundleID: ChromeSetup.bundleID))) {
                MainActor.assumeIsolated { model.reloadChrome() }
            }
        }
        installMainMenu()
        guard let window else { return }
        if first, !window.setFrameUsingName("TCUSettings") { window.center() }
        window.setFrameAutosaveName("TCUSettings")
        if height > 0 { fit(height, animated: false) }  // a restored frame may be stale
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()  // cooperative activation may refuse when a CLI asked
        AppFront.show()
    }

    var currentWindow: NSWindow? { window }

    func build() {
        let host = NSHostingController(rootView: SettingsView(model: model))
        host.sizingOptions = []  // `fit` sizes the window, keeping its top edge and animating
        host.safeAreaRegions = []  // the product name sits in the transparent title bar
        let window = NSWindow(contentViewController: host)
        window.setContentSize(CGSize(width: PolicyStyle.Settings.width, height: 600))
        model.onHeight = { [weak self] h in
            guard let self else { return }
            fit(h, animated: height > 0 && !model.switchingPage)  // a tab switch snaps; in-page changes ease
        }
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.title = PolicyStyle.productName
        window.titleVisibility = .visible
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = Brand.paperColor
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        self.window = window
    }

    private var height: CGFloat = 0

    /// Resizes the window to the content's `h`, top edge fixed: 200 ms ease-out, at once under Reduce Motion or
    /// before the first fit.
    private func fit(_ h: CGFloat, animated: Bool) {
        guard let window, h > 0 else { return }
        height = h
        let old = window.frame
        guard abs(old.height - h) > 0.5 else { return }
        let frame = CGRect(x: old.minX, y: old.maxY - h, width: old.width, height: h)  // full-size content: frame = content
        if !animated || !window.isVisible || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            window.setFrame(frame, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().setFrame(frame, display: true)
        }
    }

    /// Back from System Settings (permissions) or a hand edit: pick up the current state.
    public func windowDidBecomeKey(_ notification: Notification) { model.reload() }

    public func windowWillClose(_ notification: Notification) {
        chromeWatcher = nil
        if !OnboardingWindowController.shared.isOpen { NSApp.setActivationPolicy(.accessory) }
    }

    // MARK: Menu bar while regular

    private var menuInstalled = false

    /// An accessory app has no main menu; a regular one needs at least Edit (⌘C/⌘V in text fields), ⌘W and ⌘Q.
    func installMainMenu() {
        guard !menuInstalled else { return }
        menuInstalled = true
        let name = PolicyStyle.productName
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command,
                  target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = target
            return i
        }
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let holder = NSMenuItem()
            holder.submenu = NSMenu(title: title)
            items.forEach(holder.submenu!.addItem)
            main.addItem(holder)
        }
        submenu(name, [
            item("About \(name)", #selector(showAbout), target: self),
            item("Check for Updates…", #selector(checkForUpdates), target: self), .separator(),
            item("Settings…", #selector(showSettings), ",", target: self), .separator(),
            item("Uninstall \(name)…", #selector(uninstall), target: self), .separator(),
            item("Hide \(name)", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))), .separator(),
            item("Quit \(name)", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", [.command, .shift]), .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"), item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        submenu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        NSApp.mainMenu = main
    }

    @objc private func checkForUpdates() { Support.checkForUpdates() }

    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(options: [.applicationVersion: AppVersion.label, .version: AppVersion.build])
    }
    @objc private func uninstall() { Support.uninstall() }
    @objc private func showSettings() { show() }
}

/// A window of this menu-bar app is opening: the app becomes a regular app, in front, with its own menu bar.
/// Two things go wrong with `NSApp.activate()` alone. Cooperative activation is refused when the request did not
/// come from the app in front (a CLI, an agent's launch); the SkyLight front call (FocusGuard's) is not. And an
/// accessory app that turns regular while it is already active (the status menu was just used) keeps showing the
/// previous app's menu bar until it is activated again: stepping to the Dock and back makes the system redraw it.
@MainActor enum AppFront {
    static func show() {
        let wasRegular = NSApp.activationPolicy() == .regular
        NSApp.setActivationPolicy(.regular)
        if wasRegular, NSApp.isActive { return }
        if !wasRegular, NSApp.isActive {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.activate()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            NSApp.activate()
            if !NSApp.isActive { _ = FocusGuard.shared.setFront?(getpid()) }
        }
    }
}

/// The Cursor row: Mark, Classic (also shown for the hand-set `arrow` and `dot` styles) or Off.
enum CursorChoice: String, CaseIterable, Identifiable {
    case two, classic, off
    var id: Self { self }
    var title: String { switch self { case .two: "Mark"; case .classic: "Classic"; case .off: "Off" } }

    init(_ c: OverlayConfig) { self = !c.cursor.enabled ? .off : c.cursor.style == .two ? .two : .classic }

    func apply(to c: inout OverlayConfig) {
        switch self {
        case .off: c.cursor.enabled = false
        case .two: c.cursor.enabled = true; c.cursor.style = .two
        case .classic: c.cursor.enabled = true; if c.cursor.style == .two { c.cursor.style = .classic }
        }
    }
}

extension OverlayConfig.Presence {
    var title: String { switch self { case .menubar: "Menu bar"; case .banner: "Banner" } }
}

extension OverlayConfig.ViewerMode {
    var title: String { switch self { case .auto: "When hidden"; case .always: "Always"; case .never: "Never" } }
}

enum SettingsPage: String, CaseIterable { case cursor = "Cursor", agents = "Agents" }

/// The Desks row: agents' launches go onto desks (`desks.enabled`), or onto the user's screen.
enum DeskChoice: CaseIterable {
    case off, on
    var title: String { self == .on ? "On" : "Off" }
    /// Writes `desks.enabled`, keeping every other key (the service drops its desks when it turns off).
    static func store(_ on: Bool, at url: URL) throws {
        var root = try ConfigFile.read(url)
        ConfigFile.set(&root, [DeskText.configKey, "enabled"], on)
        try ConfigFile.write(root, to: url)
    }
}

/// State of the Settings window. Every edit of `overlay` / `ui` is written to disk at once (the overlay,
/// banner and viewer re-read the file by mtime and also refresh on `ConfigFile.didChange`).
@MainActor
final class SettingsModel: ObservableObject {
    var configURL = OverlayConfig.defaultURL
    /// UI demo only: fixed statuses instead of TCC.
    var permissionsOverride: TCUPermissionsStatus?

    @Published var overlay = OverlayConfig() { didSet { save() } }
    @Published var ui = PolicyUIConfig() { didSet { save() } }
    /// `desks.enabled`. Written only when the row changes it (never by Reset or another row's save).
    @Published var desks = false {
        didSet {
            guard !loading, desks != oldValue else { return }
            do { try DeskChoice.store(desks, at: configURL); error = nil } catch { self.error = "\(error)" }
        }
    }
    /// This Mac can make desks (the UI demo always shows the row live).
    var desksAvailable: Bool { stillStage || DeskManager.shared.available }
    @Published private(set) var permissions = TCUPermissionsStatus(accessibility: false, screenRecording: false)
    @Published var error: String?
    /// What the stage illustrates (the row last hovered, focused or changed) and a state pinned from the key.
    @Published var page = SettingsPage.cursor {
        didSet { if page != oldValue { pageSwitchedAt = Date() } }
    }
    private var pageSwitchedAt = Date.distantPast
    /// Just switched tabs: the window takes the new page's height at once rather than easing into it.
    var switchingPage: Bool { Date().timeIntervalSince(pageSwitchedAt) < 0.25 }
    /// The Agents page: the same agent rows (and one-click Add) as onboarding.
    let perms = PermissionsModel()
    /// Chrome is ready for agents (the connector, and the extension on in a profile), and the row's words for it.
    @Published private(set) var chrome = (connected: false, text: "")
    @Published var topic = Topic.presence
    @Published var pinned: AgentState?
    /// UI demo: no stage animations (an occluded offscreen window never runs them).
    var stillStage = false
    /// The content's height whenever it changes (the window controller resizes to it).
    var onHeight: ((CGFloat) -> Void)?
    /// Size and list changes: 200 ms ease-out; none under Reduce Motion or in the UI demo.
    var motion: Animation? {
        stillStage || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeOut(duration: 0.2)
    }
    private var loading = false

    func reload() {
        loading = true
        defer { loading = false }
        do {
            let data = try JSONSerialization.data(withJSONObject: try ConfigFile.read(configURL))
            let o = OverlayConfig.parse(data), u = PolicyUIConfig.parse(data)
            if o != overlay { overlay = o }
            if u != ui { ui = u }
            let d = TCUConfig.load(from: configURL).desksEnabled
            if d != desks { desks = d }
            error = nil
        } catch {
            self.error = "\(error)"
        }
        let p = permissionsOverride ?? PermissionsWindowController.status()
        if p != permissions { permissions = p }
        perms.refreshAgents()
        reloadChrome()
    }

    func reloadChrome() {
        let c = BrowserBridge.chromeSummary(bridge: BrowserBridge.chromeRegistered(home: perms.home, bundleID: ChromeSetup.bundleID),
                                            profiles: BrowserBridge.chromeProfiles(home: perms.home))
        if c != chrome {
            chromeLog.info("Settings row: \(c.text, privacy: .public)")
            chrome = c
        }
    }

    private func save() {
        guard !loading else { return }
        do {
            var root = try ConfigFile.read(configURL)
            overlay.store(in: &root)
            ui.store(in: &root)
            try ConfigFile.write(root, to: configURL)
            error = nil
        } catch {
            self.error = "\(error)"
        }
    }

    /// Back to the defaults for every key this window edits; other keys are kept.
    func resetToDefaults() {
        loading = true
        overlay = OverlayConfig()
        ui = PolicyUIConfig()
        loading = false
        save()
    }

    /// "0.1.0 beta", or "dev" outside the app bundle.
    static var version: String { AppVersion.label }

    func openAccessibility() { Permission.accessibility.open() }
    func openScreenRecording() { Permission.screenRecording.open() }
}

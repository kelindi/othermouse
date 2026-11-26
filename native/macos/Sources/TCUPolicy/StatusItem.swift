import AppKit
import TCUOverlay
import TCUProtocol
import TCUDesk

/// Menu-bar item: the two-pointer mark, colored by the agent's state while a
/// session is live (`AgentStateFeed`); menu = "Computer Use" feature row (icon, active-app icon stack), Stop Using
/// <App> per app (with Bring <App> Here / Send <App> to Its Desk under it for a desk app), history items, Settings… (⌘,), Add to Agents… (Settings' Agents page), Connect Chrome…, Set up… (onboarding), Pause / Resume, Open at Login, Check for Updates…,
/// Copy Diagnostics, Quit.
@MainActor
public final class StatusItemController: NSObject, NSMenuDelegate {
    public static let shared = StatusItemController()
    private var item: NSStatusItem?
    private var active = false
    /// Extra items (e.g. Computer History, TCUExtras) rendered before "Settings…"; called each time the menu opens.
    public var extraItems: (@MainActor () -> [NSMenuItem])?

    public func install() {
        guard item == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        self.item = item
        AgentStateFeed.shared.observe { [weak self] _ in self?.refresh() }
        // A new agent color (Settings) recolors the glyph now, not at the next state change.
        NotificationCenter.default.addObserver(forName: ConfigFile.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        setActive(!PolicyEngine.shared.activeSessions.isEmpty)
    }

    /// Sessions started or ended: idle glyph without a session, the agent's state with one.
    public func setActive(_ active: Bool) {
        self.active = active
        refresh()
    }

    private func refresh() {
        let state = active ? AgentStateFeed.shared.state : nil
        item?.button?.image = PolicyStyle.statusImage(state)
        item?.button?.toolTip = PolicyStyle.productName + (PauseState.isPaused ? " · Paused" : state.map { " · \($0.title)" } ?? "")
    }

    /// The status item's horizontal center in global coordinates, if it is on `screen` (cards drop from it).
    func anchorX(on screen: ScreenGeometry) -> CGFloat? {
        guard let f = item?.button?.window?.frame, f.width > 0, screen.frame.contains(CGPoint(x: f.midX, y: f.midY)) else { return nil }
        return f.midX
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        Self.populate(menu, target: self, extra: extraItems?() ?? [])
    }

    /// Builds the menu; static so the UI demo can render it without a status item.
    static func populate(_ menu: NSMenu, target: StatusItemController?, extra: [NSMenuItem]) {
        var seen = Set<String>()
        let apps = PolicyEngine.shared.activeSessions.sorted { $0.startedAt < $1.startedAt }
            .map(\.app).filter { seen.insert($0.bundleIdentifier).inserted }
        let row = NSMenuItem()
        row.view = FeatureRowView(title: "Computer Use", state: apps.isEmpty ? nil : AgentStateFeed.shared.state,
                                  appPaths: apps.map(\.appPath), config: OverlayConfig.current())
        menu.addItem(row)
        if apps.isEmpty {
            let none = NSMenuItem(title: "No Active Sessions", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        // Desk apps (TCUDesk) sit under the app they belong to: "Bring <App> Here" / "Send <App> to Its Desk",
        // indented under "Stop Using <App>", or under the app's name once its session is over. Nothing when desks are off.
        let deskApps = DeskManager.shared.isEnabled() ? DeskManager.shared.status().desks.flatMap(\.apps) : []
        var listed = Set<Int32>()
        for app in apps {
            let stop = NSMenuItem(title: "Stop Using \(app.displayName)", action: #selector(stop(_:)), keyEquivalent: "")
            stop.image = NSImage(systemSymbolName: "stop.circle", accessibilityDescription: nil)
            stop.representedObject = app.bundleIdentifier
            stop.target = target
            menu.addItem(stop)
            if let d = deskApps.first(where: { $0.pid == app.pid }) ?? deskApps.first(where: { $0.bundleIdentifier == app.bundleIdentifier }) {
                menu.addItem(deskItem(d, target: target))
                listed.insert(d.pid)
            }
        }
        for d in deskApps where !listed.contains(d.pid) {
            let name = NSMenuItem(title: d.name, action: nil, keyEquivalent: "")
            name.isEnabled = false
            if let icon = NSRunningApplication(processIdentifier: d.pid)?.icon {
                icon.size = NSSize(width: 16, height: 16)
                name.image = icon
            }
            menu.addItem(name)
            menu.addItem(deskItem(d, target: target))
        }
        if PolicyEngine.shared.hasStoppedConversations {  // "Stop Using <App>" lasts until a real turn end or this
            let resume = NSMenuItem(title: "Resume Agents", action: #selector(resume), keyEquivalent: "")
            resume.image = NSImage(systemSymbolName: "play.circle", accessibilityDescription: nil)
            resume.target = target
            menu.addItem(resume)
        }
        menu.addItem(.separator())
        if !extra.isEmpty {
            extra.forEach(menu.addItem)
            if extra.last?.isSeparatorItem == false { menu.addItem(.separator()) }
        }
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = target
        menu.addItem(settings)
        for (title, action) in [("Add to Agents…", #selector(showAgents)), ("Connect Chrome…", #selector(showChrome)),
                                ("Set up…", #selector(showSetup))] {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = target
            menu.addItem(i)
        }
        menu.addItem(.separator())
        func add(_ title: String, _ action: Selector, on: Bool = false) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = target
            i.state = on ? .on : .off
            menu.addItem(i)
        }
        let name = PolicyStyle.productName
        add(PauseState.isPaused ? "Resume \(name)" : "Pause \(name)", #selector(togglePause))
        add("Open at Login", #selector(toggleLogin), on: LoginItem.isEnabled)
        menu.addItem(.separator())
        add("Check for Updates…", #selector(checkForUpdates))
        add("Copy Diagnostics", #selector(copyDiagnostics))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit \(PolicyStyle.productName)", action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
    }

    /// One desk app's move item, indented under its app; the same glyphs as the viewer's button.
    private static func deskItem(_ d: TCUDeskApp, target: StatusItemController?) -> NSMenuItem {
        let item = NSMenuItem(title: d.here ? DeskText.sendBack(d.name) : DeskText.bringHere(d.name),
                              action: #selector(moveDeskApp(_:)), keyEquivalent: "")
        item.image = NSImage(systemSymbolName: d.here ? "pip.enter" : "pip.exit", accessibilityDescription: nil)
        item.indentationLevel = 1
        item.representedObject = [Int(d.pid), d.here ? 0 : 1]  // pid, bring here?
        item.target = target
        return item
    }

    @objc private func stop(_ sender: NSMenuItem) {
        let bundleID = sender.representedObject as? String
        Task { await PolicyEngine.shared.userPressedEscape(bundleID: bundleID) }
    }
    @objc private func resume() { PolicyEngine.shared.resume() }
    @objc private func moveDeskApp(_ sender: NSMenuItem) {
        guard let v = sender.representedObject as? [Int], v.count == 2 else { return }
        let pid = Int32(v[0])
        if v[1] == 1 { DeskManager.shared.bringHere(pid: pid) } else { Task { await DeskManager.shared.sendBack(pid: pid) } }
    }
    @objc private func showSetup() { OnboardingWindowController.shared.show() }
    @objc private func showAgents() { SettingsWindowController.shared.show(page: .agents) }
    @objc private func showChrome() { OnboardingWindowController.shared.show(step: .browser) }
    @objc private func toggleLogin() { LoginItem.set(!LoginItem.isEnabled) }
    @objc private func checkForUpdates() { Support.checkForUpdates() }
    @objc private func copyDiagnostics() { Support.copyDiagnostics() }
    /// Pausing also stops whatever an agent is doing now; the gate refuses the rest until Resume.
    @objc private func togglePause() {
        let paused = !PauseState.isPaused
        PauseState.set(paused)
        if paused { Task { await PolicyEngine.shared.userPressedEscape() } }
        refresh()
    }
    @objc private func showSettings() { SettingsWindowController.shared.show() }
}

/// The menu's "Computer Use" row on a 260 × 34 grid (icon at 17 pt, 17 pt
/// trailing inset), in the brand's quiet language: the mark at 16 pt (label-colored when idle, the
/// agent's colors when a session is live), the title, a small lime live dot (`ui.activeColor`), the active apps'
/// icons (17 pt, overlapping 5). No chevron: the row has no submenu.
final class FeatureRowView: NSView {
    let title: String
    let state: AgentState?
    let icons: [NSImage]
    let config: OverlayConfig

    init(title: String, state: AgentState?, appPaths: [String], config: OverlayConfig) {
        self.title = title
        self.state = state
        self.config = config
        self.icons = appPaths.prefix(5).map { NSWorkspace.shared.icon(forFile: $0) }
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 34))
        autoresizingMask = .width
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(title + (state.map { ", \($0.title)" } ?? ", idle"))
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let inset: CGFloat = 17, side: CGFloat = 16
        let box = NSRect(x: inset + 4, y: (bounds.height - side) / 2, width: side, height: side)
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.translateBy(x: box.minX, y: box.maxY)
            ctx.scaleBy(x: side / 30.4, y: -side / 30.4)
            let dark = effectiveAppearance.isDark
            if let state {
                let g = MarkGlyph.forState(state, dark: dark, config: config)
                PolicyStyle.drawMark(ctx, front: g.cgColor(g.front, dark: dark), trail: g.cgColor(g.trail, dark: dark),
                                     frontHollow: g.frontHollow)
            } else {
                let label = NSColor.labelColor.withAlphaComponent(0.85).cgColor
                PolicyStyle.drawMark(ctx, front: label, trail: label)
            }
            ctx.restoreGState()
        }

        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.labelColor]
        let size = (title as NSString).size(withAttributes: attrs)
        let titleX = box.maxX + 9
        (title as NSString).draw(at: NSPoint(x: titleX, y: (bounds.height - size.height) / 2), withAttributes: attrs)
        if state != nil {
            PolicyUIConfig.load().activeNSColor.setFill()
            NSBezierPath(ovalIn: NSRect(x: titleX + size.width + 7, y: bounds.midY - 2.5, width: 5, height: 5)).fill()
        }

        let icon: CGFloat = 17, overlap: CGFloat = 5
        var x = bounds.width - inset - CGFloat(icons.count) * (icon - overlap) - overlap
        for image in icons {
            image.draw(in: NSRect(x: x, y: (bounds.height - icon) / 2, width: icon, height: icon))
            x += icon - overlap
        }
    }
}

import AppKit
import SwiftUI
import TCUOverlay
import TCUProtocol
import TCUDesk

/// Policy, consents, sessions, permissions.
public enum TCUPolicyModule {
    /// Registers this target's request handlers. Called once by TCUService at startup.
    public static func register(into router: RequestRouter, engine: PolicyEngine = .shared) {
        TestDrive.router = router
        router.register(ComputerUseIPCListAppsRequest.self) { _, _ in AppResolver.listApps() }

        router.register(ComputerUseIPCAppPolicyRequest.self) { req, ctx in
            return AppPolicy.evaluate(try AppResolver.resolve(req.app), hosts: AgentHosts.apps(of: ctx.senderPID))
        }

        router.register(ComputerUseIPCAppStopRequest.self) { _, ctx in
            if let app = ctx.app {
                await engine.stopSession(conversation: ctx.turn?.conversationID ?? "default", bundleID: app.bundleIdentifier)
            }
            return ComputerUseIPCEmptyResponse()
        }

        router.register(ComputerUseIPCAppModifyRequest.self) { req, ctx in
            guard let app = ctx.app else { return ComputerUseIPCEmptyResponse() }
            try AppWriters.shared.acquire(app.pid)
            defer { AppWriters.shared.release(app.pid) }
            await Foreground.modify(pid: app.pid, req.modification)
            return ComputerUseIPCEmptyResponse()
        }

        router.register(ComputerUseIPCFrontmostWindowRequest.self) { _, _ in
            guard let front = NSWorkspace.shared.frontmostApplication else {
                throw ServiceError(.runningApplicationNotFound, "Could not find a running application for 'frontmost'.")
            }
            return ComputerUseIPCFrontmostWindow(bundleIdentifier: front.bundleIdentifier ?? "",
                                                 name: front.localizedName ?? "",
                                                 windowTitle: focusedWindowTitle(pid: front.processIdentifier))
        }

        router.register(ComputerUseIPCTurnEndedRequest.self) { req, _ in
            await engine.turnEnded(threadID: req.threadID, turnID: req.turnID, idle: req.idle == true)
            return ComputerUseIPCEmptyResponse()
        }

        router.register(TCUSpatialClaimRequest.self) { _, ctx in
            guard ProcessInfo.processInfo.environment["TCU_SPATIAL_HANDOFF"] == "1",
                  let conversation = ctx.turn?.conversationID else { return TCUSpatialClaimResult() }
            return await SpatialInboxCoordinator.shared.claim(pid: ctx.senderPID, conversation: conversation)
        }

        router.register(TCUShowSettingsRequest.self) { _, _ in
            await SettingsWindowController.shared.show()
            return ComputerUseIPCEmptyResponse()
        }

        router.register(TCUPermissionsStatusRequest.self) { req, _ in
            let status = await PermissionsWindowController.status()
            if req.prompt && !(status.accessibility && status.screenRecording) {
                await PermissionsWindowController.shared.show()
            }
            return status
        }
    }

    /// The `RequestRouter.gate` closure.
    public static func gate(engine: PolicyEngine = .shared) -> @Sendable (String, Data, RequestContext) async throws -> RequestContext {
        { try await engine.gate(typeName: $0, request: $1, context: $2) }
    }

    /// Service-side wiring: switch-key tap and focus guard follow the sessions (and the desk apps), app-quit and idle expiry
    /// end sessions, desks, status item. Call on the main thread after NSApplication is set up. `setFront` re-fronts a pid (TCUActions);
    /// without it the focus guard stays off.
    @MainActor
    public static func start(engine: PolicyEngine = .shared, setFront: (@Sendable (Int32) -> Bool)? = nil) {
        FocusGuard.shared.setFront = setFront
        engine.onUserStopped = {
            HostNotifier.broadcast("userStopped")
            Task { @MainActor in ConsentPanel.denyAll() }
        }
        engine.onUserResumed = { HostNotifier.broadcast("userResumed") }
        engine.onSessionsChanged = { count in
            Task { @MainActor in
                InputMonitor.setActive(count > 0)
                StatusItemController.shared.setActive(count > 0)
                let apps = engine.activeSessions.map(\.app)
                FocusGuard.shared.setSessionApps(Set(apps.map(\.pid)), bundleIDs: Set(apps.map(\.bundleIdentifier)))
            }
        }
        PauseHotKey.register()
        if ProcessInfo.processInfo.environment["TCU_SPATIAL_UI"] == "1" { SpatialHotKey.register() }
        TCUDeskModule.start(isEnabled: { DeskPolicy.enabled(config: TCUConfig.load().desksEnabled) }, setFront: setFront) {
            FocusGuard.shared.setDeskApps(DeskManager.shared.deskPIDs)
        }
        NotificationCenter.default.addObserver(forName: ConfigFile.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DeskManager.shared.checkEnabled() }  // desks turned off: windows out now
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            Task { await engine.appTerminated(pid: pid) }
        }
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in Task { await engine.expireIdleSessions() } }
        StatusItemController.shared.install()
        OnboardingWindowController.shared.start()
        FirefoxReconnect.shared.start()
        _ = Support.updater
    }

    static func focusedWindowTitle(pid: Int32) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        var window: CFTypeRef?
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        var title: CFTypeRef?
        AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title)
        return title as? String
    }
}

/// `AppModify`: real activation, and handing focus back to whoever was frontmost before.
enum Foreground {
    nonisolated(unsafe) private static var previous: NSRunningApplication?

    @MainActor
    static func modify(pid: Int32, _ modification: ComputerUseIPCAppModifyRequest.Modification) async {
        switch modification {
        case .activate:
            let front = NSWorkspace.shared.frontmostApplication
            if front?.processIdentifier != pid { previous = front }
            ExpectedActivations.shared.expect(pid: pid, for: 2)  // the agent asked: the focus guard leaves it in front
            await activate(NSRunningApplication(processIdentifier: pid))
        case .deactivate:
            if let previous, !previous.isTerminated {
                ExpectedActivations.shared.expect(pid: previous.processIdentifier, for: 2)
                await activate(previous)
            }
            previous = nil
        }
    }

    /// Public LaunchServices activation; swap for `_SLPSSetFrontProcessWithOptions` if it
    /// gets refused under cooperative activation.
    @MainActor
    private static func activate(_ app: NSRunningApplication?) async {
        guard let url = app?.bundleURL else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.addsToRecentItems = false
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: config)
    }
}

// MARK: UI demo (`TCUService --ui-demo banner|ask|stop|permissions|onboarding|settings|status|cursor|recording|glance|desk|all`)

extension TCUPolicyModule {
    /// Shows the policy UIs with fake data, never starts IPC. With `TCU_UI_DEMO_OUT=<dir>` each UI is written there as
    /// light and dark PNGs drawn offscreen (no Screen Recording prompt; windows stay transparent) and the process exits
    /// after a few seconds. `extra` adds demos owned by other targets (recording controls, the viewer's glance chip).
    @MainActor
    public static func runUIDemo(_ kind: String, extra: [String: @MainActor (URL?) -> Void] = [:]) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if let look = ProcessInfo.processInfo.environment["TCU_UI_DEMO_APPEARANCE"] {
            app.appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
        }
        let out = ProcessInfo.processInfo.environment["TCU_UI_DEMO_OUT"].map { URL(fileURLWithPath: $0) }
        if let out { try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true) }
        let all = kind == "all"
        func want(_ k: String...) -> Bool { all || k.contains(kind) }
        var shots: [() -> Void] = []
        var exitAfter: Double = out == nil ? 8 : 2

        if want("banner"), let out { DemoSheets.banner(out) }
        if want("dragcard"), let out { DragToSettings.demo(out) }
        if kind == "chromesetup" {  // live only: TCU_CHROME_BUNDLE_ID=<a test Chromium> TCU_EXTENSION_DIR=<dir> [TCU_CHROME_PROFILE=<folder>]
            AgentActivityHub.shared.add(AgentOverlay.shared)
            Task { @MainActor in
                let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TCU_EXTENSION_DIR"] ?? "")
                let profile = ProcessInfo.processInfo.environment["TCU_CHROME_PROFILE"]
                do { try await ChromeSetup.run(extensionDir: dir, profile: profile); print("chrome setup: done") } catch { print("chrome setup: \(error.localizedDescription)") }
                exit(0)
            }
            exitAfter = 60
        }
        if want("ask") {
            if let out { DemoSheets.ask(out) } else { DemoSheets.consent().present() }
        }
        if want("stop", "esc") {
            if let out { DemoSheets.stop(out) } else { TitleCard.shared.show("Paused", hold: 3) }
        }
        if want("permissions") {
            if let out { exitAfter = max(exitAfter, DemoSheets.permissions(out)) } else {
                let perms = PermissionsWindowController.shared
                perms.statusOverride = TCUPermissionsStatus(accessibility: true, screenRecording: false)
                perms.show()
            }
        }
        if want("onboarding") {
            if let out { exitAfter = max(exitAfter, DemoSheets.onboarding(out)) } else {
                let o = OnboardingWindowController.shared
                let home = DemoSheets.fakeHome("onboarding")
                o.configURL = home.appendingPathComponent(".tcu/config.json")  // never the user's
                o.model.perms.home = home
                o.model.perms.systemDirs = []
                o.model.perms.apps = { _ in nil }
                o.model.statusOverride = TCUPermissionsStatus(accessibility: true, screenRecording: false)
                o.show()
                exitAfter = 600
            }
        }
        if want("status") {
            // The menu-bar glyph in every state on a light and a dark menu bar (18 pt, and 4× below it), then the
            // menu's feature row idle, acting and looking with three apps; once per agent color (`status-<color>.png`).
            for (name, hex) in [("violet", "#5b2dd6"), ("ink", "#0a0a0a"), ("white", "#ffffff"), ("orange", "#ff8a00")] {
            var config = OverlayConfig()
            config.cursor.color = RGBA(hex: hex)
            let states: [AgentState?] = [nil, .acting, .observing, .waiting, .error, .paused]
            let apps = ["/System/Applications/Notes.app", "/System/Applications/Calculator.app", "/System/Applications/Calendar.app"]
            let sheet = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 2 * 132 + 3 * 34))
            sheet.wantsLayer = true
            sheet.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            for (row, dark) in [false, true].enumerated() {
                let panel = NSView(frame: NSRect(x: 0, y: 102 + CGFloat(1 - row) * 132, width: 520, height: 132))
                panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                panel.wantsLayer = true
                panel.layer?.backgroundColor = (dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.93, alpha: 1)).cgColor
                for (i, state) in states.enumerated() {
                    let image = PolicyStyle.statusImage(state, config: config)
                    let tint: NSColor? = image.isTemplate ? (dark ? .white : .black) : nil
                    for (side, y) in [(CGFloat(18), CGFloat(104)), (72, 24)] {
                        let v = NSImageView(frame: NSRect(x: 24 + CGFloat(i) * 82 + (72 - side) / 2, y: y, width: side, height: side))
                        v.image = image
                        v.imageScaling = .scaleProportionallyUpOrDown
                        v.contentTintColor = tint
                        panel.addSubview(v)
                    }
                    let label = NSTextField(labelWithString: state?.rawValue ?? "idle")
                    label.font = .systemFont(ofSize: 10)
                    label.textColor = .secondaryLabelColor
                    label.alignment = .center
                    label.frame = NSRect(x: 24 + CGFloat(i) * 82 - 5, y: 4, width: 82, height: 14)
                    panel.addSubview(label)
                }
                sheet.addSubview(panel)
            }
            for (i, state) in [nil, AgentState.acting, .observing].enumerated() {
                let row = FeatureRowView(title: "Computer Use", state: state, appPaths: state == nil ? [] : apps, config: config)
                row.frame.origin.y = CGFloat(2 - i) * 34
                sheet.addSubview(row)
            }
            let window = NSWindow(contentRect: sheet.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = sheet
            window.setFrameOrigin(NSPoint(x: 80, y: 120))
            if out != nil { window.alphaValue = 0.01 }
            window.orderFrontRegardless()
            shots.append { out.map { PolicyStyle.snapshot(sheet, to: $0.appendingPathComponent("status-\(name).png")) } }
            }
            let menu = NSMenu()
            StatusItemController.populate(menu, target: nil)
            print(menu.items.map { $0.isSeparatorItem ? "---" : ($0.view != nil ? "[feature row]" : $0.title) }.joined(separator: "\n"))
        }
        if want("cursor") {
            shots.append {
                guard let out else { return }
                for (name, hex) in [("violet", "#5b2dd6"), ("white", "#ffffff"), ("orange", "#ff8a00")] {
                    var config = OverlayConfig()
                    config.cursor.color = RGBA(hex: hex)
                    for k in [1, 4] {
                        try? cursorSheet(scale: CGFloat(k), config: config)?.write(to: out.appendingPathComponent("cursor-\(name)-\(k)x.png"))
                    }
                }
            }
        }
        if want("settings") { exitAfter = max(exitAfter, settingsDemo(out: out)) }
        for (k, f) in extra where want(k) { f(out) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { shots.forEach { $0() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + exitAfter) { exit(0) }
        app.run()
        exit(0)
    }
}

/// Offscreen contact sheets for the UI demo: each surface placed on a fake top-of-screen (menu bar with the status
/// item) exactly where `PresenceLayout` puts it, light and dark.
@MainActor
enum DemoSheets {
    static let width: CGFloat = 760
    /// Where the fake status item sits (its center).
    static let statusX: CGFloat = width - 92

    /// A strip `height` tall standing for the top of a screen, under a 24 pt menu bar.
    static func screen(height: CGFloat) -> ScreenGeometry {
        ScreenGeometry(frame: CGRect(x: 0, y: 0, width: width, height: height), menuBarBottom: height - 24)
    }

    /// The forbidden-target override consent, as the demo card.
    static func consent(surfaces: Surfaces = OverlayConfig.current().surfaces) -> ConsentPanel {
        ConsentPanel(title: "Terminals and agent apps",
                     question: "Let agents use terminals, code editors and agent apps?",
                     detail: "From a terminal or an agent app, an agent can run any command on this Mac. The app hosting the asking "
                        + "agent stays off-limits.",
                     allow: "Allow", surfaces: surfaces)
    }

    /// A view as an image: layer-hosting views via their layer tree, others via `cacheDisplay`.
    static func image(_ view: NSView, dark: Bool) -> CGImage? {
        if view.appearance == nil { view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua) }
        view.layoutSubtreeIfNeeded()
        if view is StatusPillView {
            return view.layerPNG(scale: 2).flatMap { NSBitmapImageRep(data: $0)?.cgImage }
        }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.cgImage
    }

    /// Draws strips top to bottom into one PNG: each a desk with a menu bar (menus on the left, the status item at
    /// `statusX` showing `status` and a clock on the right), its items at their frames (screen
    /// coordinates, y up), and a small label.
    static func write(_ url: URL, dark: Bool, config: OverlayConfig = OverlayConfig(),
                      strips: [(label: String, g: ScreenGeometry, status: AgentState?, items: [(NSView, CGRect)])]) {
        let scale: CGFloat = 2, total = strips.reduce(0) { $0 + $1.g.frame.height }
        guard let ctx = CGContext(data: nil, width: Int(width * scale), height: Int(total * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        ctx.scaleBy(x: scale, y: scale)
        var y = total
        for strip in strips {
            let g = strip.g
            y -= g.frame.height
            ctx.saveGState()
            ctx.translateBy(x: 0, y: y)
            ctx.setFillColor(dark ? CGColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 1) : CGColor(srgbRed: 0.9, green: 0.91, blue: 0.93, alpha: 1))
            ctx.fill(g.frame)
            ctx.setFillColor(dark ? CGColor(gray: 0.16, alpha: 1) : CGColor(gray: 0.97, alpha: 1))
            ctx.fill(CGRect(x: 0, y: g.menuBarBottom, width: width, height: g.frame.maxY - g.menuBarBottom))
            let fg = dark ? NSColor.white : NSColor.black
            let menuText: [NSAttributedString.Key: Any] = [.font: NSFont.menuBarFont(ofSize: 13), .foregroundColor: fg]
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
                let mid = g.menuBarBottom + (g.frame.maxY - g.menuBarBottom) / 2
                ("\u{F8FF}  Finder   File   Edit   View   Go" as NSString).draw(at: CGPoint(x: 14, y: mid - 8), withAttributes: menuText)
                ("Mon 9:41" as NSString).draw(at: CGPoint(x: width - 70, y: mid - 8), withAttributes: menuText)
                let glyph = PolicyStyle.statusImage(strip.status, config: config)
                let box = CGRect(x: statusX - 9, y: mid - 9, width: 18, height: 18)
                if glyph.isTemplate {
                    NSImage(size: box.size, flipped: false) { r in glyph.draw(in: r); fg.set(); r.fill(using: .sourceAtop); return true }.draw(in: box)
                } else { glyph.draw(in: box) }
            }
            for (view, frame) in strip.items {
                if let img = image(view, dark: dark) { ctx.draw(img, in: frame) }
            }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            (strip.label as NSString).draw(at: CGPoint(x: 14, y: 8), withAttributes: [.font: Brand.mono(10),
                                                                                    .foregroundColor: dark ? NSColor(white: 0.55, alpha: 1) : NSColor(white: 0.45, alpha: 1)])
            NSGraphicsContext.current = nil
            ctx.restoreGState()
        }
        if let img = ctx.makeImage(), let png = NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
    }

    /// The banner (`banner-<look>.png`).
    static func banner(_ out: URL) {
        for (look, dark) in [("light", false), ("dark", true)] {
            var config = OverlayConfig()
            config.presence = .banner
            config.banner.appearance = dark ? .dark : .light
            let b = AgentOverlay.demoBanner(state: .acting, config: config)
            let s = screen(height: 96)
            let f = CGRect(x: (width - b.frame.width) / 2, y: s.menuBarBottom - 10 - b.frame.height, width: b.frame.width, height: b.frame.height)
            write(out.appendingPathComponent("banner-\(look).png"), dark: dark, strips: [("banner", s, .acting, [(b, f)])])
        }
    }

    /// The consent card per presence (`ask-<look>.png`).
    static func ask(_ out: URL) {
        for (look, dark) in [("light", false), ("dark", true)] {
            var strips: [(label: String, g: ScreenGeometry, status: AgentState?, items: [(NSView, CGRect)])] = []
            for (label, presence, large) in [
                ("menubar · ask · drops from the status item", OverlayConfig.Presence.menubar, false),
                ("banner · ask · centered", .banner, false),
                ("ui.titleCards: large · ask · black card", .banner, true),
            ] {
                let surfaces = Surfaces(presence, titleCardsLarge: large)
                let card = consent(surfaces: surfaces)
                let view = card.panel.contentView!
                let g = screen(height: large ? 330 : presence == .banner ? 280 : 240)
                var items: [(NSView, CGRect)] = []
                if surfaces.banner {
                    var c = OverlayConfig()
                    c.banner.appearance = dark ? .dark : .light
                    let b = AgentOverlay.demoBanner(state: .observing, config: c)
                    items.append((b, CGRect(x: (width - b.frame.width) / 2, y: g.menuBarBottom - 10 - b.frame.height,
                                            width: b.frame.width, height: b.frame.height)))
                }
                items.append((view, PresenceLayout.cardFrame(g, size: card.panel.frame.size, placement: surfaces.consent, anchorX: statusX)))
                strips.append((label, g, .observing, items))
            }
            write(out.appendingPathComponent("ask-\(look).png"), dark: dark, strips: strips)
        }
    }

    /// The title cards (`stop-<look>.png`).
    static func stop(_ out: URL) {
        for (look, dark) in [("light", false), ("dark", true)] {
            func card(_ title: String, _ p: OverlayConfig.Presence, _ g: ScreenGeometry, large: Bool = false) -> (NSView, CGRect) {
                TitleCard.make(title, surfaces: Surfaces(p, titleCardsLarge: large), screen: g, anchorX: statusX)
            }
            let t = screen(height: 110), big = screen(height: 300)
            write(out.appendingPathComponent("stop-\(look).png"), dark: dark, strips: [
                ("menubar · paused · under the status item", t, .paused, [card("Paused", .menubar, t)]),
                ("banner · under the menu bar", t, .paused, [card("Paused", .banner, t)]),
                ("menubar · recording saved", t, nil, [card("Take 03 saved", .menubar, t)]),
                ("ui.titleCards: large · paused", big, .paused, [card("Paused", .banner, big, large: true)]),
            ])
        }
    }

    /// A fake home: Claude Code has Other Mouse, Codex and opencode are installed without it, Cursor is not;
    /// Windsurf and Gemini CLI are detected (prompt), Zed already has it; Chrome has two profiles (Personal, Work)
    /// without the extension; cli.json (dev form) is there. Logos still come from this Mac.
    static func fakeHome(_ name: String = "agents") -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-\(name)-demo-\(getpid())")
        for dir in [".codex", ".config/opencode", ".tcu", ".codeium/windsurf", ".gemini", ".config/zed", BrowserBridge.chromeDir] {
            try? FileManager.default.createDirectory(at: home.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try? Data(#"{"mcpServers":{"othermouse":{"command":"node"}}}"#.utf8).write(to: home.appendingPathComponent(".claude.json"))
        try? Data(#"{"context_servers":{"othermouse":{}}}"#.utf8).write(to: home.appendingPathComponent(".config/zed/settings.json"))
        try? Data(#"{"node":"/bin/sh","cli":"/bin/sh"}"#.utf8).write(to: home.appendingPathComponent(".tcu/cli.json"))
        try? Data(#"{"profile":{"last_used":"Default","info_cache":{"Default":{"name":"Personal"},"Profile 1":{"name":"Work"}}}}"#.utf8)
            .write(to: home.appendingPathComponent("\(BrowserBridge.chromeDir)/Local State"))
        return home
    }

    /// Every onboarding step offscreen, light and dark, in a fake home (`onboarding-<n>-<step>[-<variant>]-<look>.png`):
    /// permissions missing, stale and on; the browser bridge missing and installed; Try it idle, without permissions,
    /// running and done. Returns the time the run needs.
    static func onboarding(_ out: URL) -> Double {
        let o = OnboardingWindowController.shared, m = o.model
        let home = fakeHome("onboarding")
        let host = home.appendingPathComponent("\(BrowserBridge.chromeDir)/NativeMessagingHosts/com.othermouse.browser.json")
        let personal = home.appendingPathComponent("\(BrowserBridge.chromeDir)/Default")
        let installHost = {
            try? FileManager.default.createDirectory(at: host.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("{}".utf8).write(to: host)
        }
        let connectPersonal = {
            installHost()
            let id = ChromeProfiles.extensionID(extensionDir: BrowserBridge.extensionDir(home: home)) ?? ""
            try? FileManager.default.createDirectory(at: personal, withIntermediateDirectories: true)
            try? Data(#"{"extensions":{"settings":{"\#(id)":{"path":"/x","disable_reasons":[]}}}}"#.utf8)
                .write(to: personal.appendingPathComponent("Secure Preferences"))
        }
        o.configURL = home.appendingPathComponent(".tcu/config.json")  // never the user's
        m.perms.home = home
        m.perms.systemDirs = []
        m.perms.apps = { _ in nil }
        m.still = true
        o.build()
        guard let w = o.currentWindow else { return 0 }
        w.alphaValue = 0.01
        w.setFrameOrigin(NSPoint(x: 80, y: 80))
        w.orderFrontRegardless()
        let on = TCUPermissionsStatus(accessibility: true, screenRecording: true)
        let half = TCUPermissionsStatus(accessibility: true, screenRecording: false)
        let off = TCUPermissionsStatus(accessibility: false, screenRecording: false)
        let shots: [(String, OnboardingStep, TCUPermissionsStatus, () -> Void)] = [
            ("1-welcome", .welcome, half, {}),
            ("2-permissions", .permissions, half, {}),
            ("2-permissions-off", .permissions, off, {}),
            ("2-permissions-both-stale", .permissions, off, {
                for p in Permission.allCases { m.returnedAt[p] = Date().addingTimeInterval(-20) }
            }),
            ("2-permissions-stale", .permissions, half, { m.returnedAt[.screenRecording] = Date().addingTimeInterval(-20) }),
            ("2-permissions-on", .permissions, on, {}),
            ("3-agents", .agents, on, {}),
            ("4-browsers", .browsers, on, {}),
            ("4-firefox", .firefox, on, {}),
            ("4-browser", .browser, on, {}),
            ("4-browser-denied", .browser, off, {
                m.bridgeError = BrowserBridge.denied
                m.showManualChrome = true
            }),
            ("4-browser-installed", .browser, on, { installHost(); m.showManualChrome = true }),
            ("4-browser-connected", .browser, on, connectPersonal),
            ("4-browser-running", .browser, on, { connectPersonal(); m.chromeSettingUp = "Profile 1" }),
            ("4-browser-failed", .browser, on, {
                connectPersonal()
                m.chromeFailure = "Couldn't find the Developer mode switch in Chrome."
                m.showManualChrome = true
            }),
            ("4a-desks", .desks, on, { m.desks = true }),
            ("4a-desks-off", .desks, on, { m.desks = false }),
            ("5-try", .tryIt, on, {}),
            ("5-try-noperms", .tryIt, half, {}),
            ("5-try-running", .tryIt, on, { m.drive = .running }),
            ("5-try-done", .tryIt, on, { m.drive = .done }),
        ]
        var t = 0.5
        for (look, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for (file, step, status, setup) in shots {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                    w.appearance = NSAppearance(named: name)
                    try? FileManager.default.removeItem(at: host)
                    try? FileManager.default.removeItem(at: personal)
                    m.chromeSettingUp = nil
                    m.chromeFailure = nil
                    m.bridgeError = nil
                    m.showManualChrome = false
                    m.returnedAt = [:]
                    m.drive = .idle
                    m.step = step
                    m.statusOverride = status
                    setup()
                    m.refresh()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + t + 0.5) {
                    PolicyStyle.snapshot(w, to: out.appendingPathComponent("onboarding-\(file)-\(look).png"))
                }
                t += 0.7
            }
        }
        return t + 0.3
    }

    /// The permissions window with its Agents section in mixed states: one permission missing, ready, ready without a
    /// recorded CLI, and ready with a prompt unfolded while an add runs (`permissions-<missing|ready|nocli|prompt>-<look>.png`).
    /// Returns the time the run needs.
    static func permissions(_ out: URL) -> Double {
        let perms = PermissionsWindowController.shared
        let home = fakeHome()
        let cli = home.appendingPathComponent(".tcu/cli.json")
        perms.agentsModel.home = home
        perms.agentsModel.systemDirs = []
        perms.agentsModel.apps = { _ in nil }
        perms.build()
        guard let w = perms.currentWindow else { return 0 }
        w.alphaValue = 0.01
        w.setFrameOrigin(NSPoint(x: 80, y: 80))
        w.orderFrontRegardless()
        var t = 0.4
        let ready = TCUPermissionsStatus(accessibility: true, screenRecording: true)
        // `nocli`: no ~/.tcu/cli.json, so one-click rows offer the Terminal command and prompts use placeholders.
        for (state, status, hasCLI) in [("missing", TCUPermissionsStatus(accessibility: true, screenRecording: false), true),
                                        ("ready", ready, true), ("nocli", ready, false), ("prompt", ready, true)] {
            for (look, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                    if hasCLI { try? Data(#"{"node":"/bin/sh","cli":"/bin/sh"}"#.utf8).write(to: cli) } else { try? FileManager.default.removeItem(at: cli) }
                    w.appearance = NSAppearance(named: name)
                    perms.statusOverride = status
                    let m = perms.agentsModel
                    m.agents[.opencode] = state == "prompt" ? .adding : nil
                    perms.refresh()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + t + 0.5) {
                    w.setContentSize(w.contentView!.fittingSize)
                    PolicyStyle.snapshot(w, to: out.appendingPathComponent("permissions-\(state)-\(look).png"))
                }
                t += 0.7
            }
        }
        return t + 0.3
    }
}

extension TCUPolicyModule {
    /// The `two` cursor (the overlay's own `CursorLayer`, default config) in every state over light and dark
    /// "content" (text bars and a color stripe, so the knockout gap shows what is behind it), rendered offscreen
    /// at `scale` px per pt. PNG data.
    @MainActor
    static func cursorSheet(scale: CGFloat, config: OverlayConfig = OverlayConfig()) -> Data? {
        let states = AgentState.allCases, tile = CGSize(width: 96, height: 76), label: CGFloat = 18
        let size = CGSize(width: tile.width * CGFloat(states.count), height: (tile.height + label) * 2)
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)  // y down from here
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        defer { NSGraphicsContext.current = nil }
        for (row, dark) in [false, true].enumerated() {
            let y0 = CGFloat(row) * (tile.height + label)
            ctx.setFillColor(dark ? CGColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1) : CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: y0, width: size.width, height: tile.height + label))
            for (i, state) in states.enumerated() {
                let x0 = CGFloat(i) * tile.width
                // Content: a few text bars and a colored stripe running under the cursor.
                ctx.setFillColor(dark ? CGColor(gray: 0.75, alpha: 0.55) : CGColor(gray: 0.2, alpha: 0.55))
                for (j, w) in [62.0, 48, 70, 40, 56].enumerated() {
                    ctx.fill(CGRect(x: x0 + 12, y: y0 + 10 + CGFloat(j) * 11, width: CGFloat(w), height: 4))
                }
                ctx.setFillColor(CGColor(srgbRed: 0.18, green: 0.55, blue: 1, alpha: 1))
                ctx.fill(CGRect(x: x0 + 44, y: y0 + 8, width: 8, height: tile.height - 14))
                let art = CursorLayer()
                art.apply(config, contentsScale: scale, dark: dark)
                art.setTrail(config.trailPaint(state, session: nil), animated: false)
                // Hosted like on screen: an unflipped (y-up) parent with the hotspot at its origin.
                let host = CALayer()
                host.addSublayer(art)
                ctx.saveGState()
                ctx.translateBy(x: x0 + 34, y: y0 + 22)
                ctx.scaleBy(x: 1, y: -1)
                host.render(in: ctx)
                ctx.restoreGState()
                let text = state.rawValue as NSString
                text.draw(at: CGPoint(x: x0 + 10, y: y0 + tile.height + 1),
                          withAttributes: [.font: NSFont.systemFont(ofSize: 10, weight: .medium),
                                           .foregroundColor: dark ? NSColor(white: 0.8, alpha: 1) : NSColor(white: 0.35, alpha: 1)])
            }
        }
        guard let image = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    /// The Settings window on throwaway files (never the user's ~/.tcu): with `out`, `settings-<look>.png`
    /// (Screen Recording missing) and `settings-empty-<look>.png` (both permissions on). Returns the time needed.
    @MainActor
    static func settingsDemo(out: URL?) -> Double {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-settings-demo-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let config = dir.appendingPathComponent("config.json")
        try? Data(#"{"computerUse":{"enabled":true}}"#.utf8).write(to: config)
        let s = SettingsWindowController.shared
        s.model.configURL = config
        s.model.permissionsOverride = TCUPermissionsStatus(accessibility: true, screenRecording: false)
        s.model.stillStage = out != nil
        s.build()
        s.model.reload()
        guard let window = s.currentWindow else { return 0 }
        window.setFrameOrigin(NSPoint(x: 80, y: 80))
        if out != nil { window.alphaValue = 0.01 }
        window.orderFrontRegardless()
        guard let out else { return 0 }
        var t = 0.6
        let pages: [(String, Bool, SettingsPage)] = [("", false, .cursor), ("-empty", true, .cursor), ("-agents", false, .agents)]
        for (variant, empty, page) in pages {
            for (look, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                    s.model.page = page
                    window.appearance = NSAppearance(named: name)
                    s.model.permissionsOverride = TCUPermissionsStatus(accessibility: true, screenRecording: empty)
                    s.model.reload()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + t + 1.2) {
                    PolicyStyle.snapshot(window, to: out.appendingPathComponent("settings\(variant)-\(look).png"))
                }
                t += 1.4
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + t) { s.model.page = .cursor }
        t += 0.3
        // Each Color swatch (and a custom color, and Cursor off, which hides the row): `settings-color-<name>-<look>.png`.
        let colors = Swatches.swatches.map { ($0.name.lowercased(), ##"{"overlay":{"cursor":{"color":"\##($0.color.hex)"}}}"##) }
            + [("custom", ##"{"overlay":{"cursor":{"color":"#00a36c"}}}"##), ("cursor-off", #"{"overlay":{"cursor":{"enabled":false}}}"#)]
        // What the stage illustrates per row: `settings-stage-<what>-<look>.png`.
        let topics: [(String, Topic, AgentState?, String)] = [
            ("presence-menubar", .presence, nil, #"{"overlay":{"presence":"menubar"}}"#),
            ("presence-banner", .presence, nil, #"{"overlay":{"presence":"banner"}}"#),
            ("viewer-auto", .viewer, nil, #"{"overlay":{"viewer":{"mode":"auto"}}}"#),
            ("viewer-always", .viewer, nil, #"{"overlay":{"viewer":{"mode":"always"}}}"#),
            ("viewer-never", .viewer, nil, #"{"overlay":{"viewer":{"mode":"never"}}}"#),
            ("trail-fixed", .trail, nil, ##"{"overlay":{"cursor":{"trail":"fixed","trailColor":"#ff2d95"}}}"##),
            ("pinned-error", .key, .error, "{}"),
            ("cursor-classic", .cursor, nil, #"{"overlay":{"cursor":{"style":"classic"}}}"#),
            ("desks-on", .desks, nil, #"{"desks":{"enabled":true}}"#),
            ("desks-off", .desks, nil, #"{"desks":{"enabled":false}}"#),
        ]
        let shots = colors.map { ("settings-color-\($0.0)", Topic.color, AgentState?.none, $0.1) }
            + topics.map { ("settings-stage-\($0.0)", $0.1, $0.2, $0.3) }
        for (look, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for (file, topic, pinned, json) in shots {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                    window.appearance = NSAppearance(named: name)
                    try? Data(json.utf8).write(to: config)
                    s.model.reload()
                    s.model.topic = topic
                    s.model.pinned = pinned
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + t + 0.7) {
                    PolicyStyle.snapshot(window, to: out.appendingPathComponent("\(file)-\(look).png"))
                }
                t += 0.8
            }
        }
        return t + 0.5
    }
}

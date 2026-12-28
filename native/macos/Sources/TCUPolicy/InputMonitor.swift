import AppKit
import TCUOverlay
import TCUProtocol

/// Listen-only event tap for app switches (FocusGuard). Enabled only while a
/// session, launch or desk exists. Needs Accessibility (not Input Monitoring) because it is listen-only.
public enum InputMonitor {
    nonisolated(unsafe) private static var tap: CFMachPort?
    /// Uptime of the user's last app-switching key: a ⌘/⌃/⌥ shortcut (⌘Tab's Tab, launcher hotkeys), Return/Enter
    /// (confirming a launcher) or ⌘ released (the end of ⌘Tab). Plain typing is not recorded. Main thread only.
    nonisolated(unsafe) private static var lastSwitchKey: TimeInterval = -.infinity
    nonisolated(unsafe) private static var commandDown = false

    nonisolated(unsafe) private static var switching = false
    nonisolated(unsafe) private static var lastAppSwitch: TimeInterval = -.infinity
    nonisolated(unsafe) private static var enabled = false
    /// A single switch can select one app. Do not let another app that activates itself
    /// immediately afterwards inherit the user's gesture.
    static func takeAppSwitch() -> TimeInterval {
        defer { lastAppSwitch = -.infinity; switching = false }
        return ProcessInfo.processInfo.systemUptime - lastAppSwitch
    }

    static var secondsSinceSwitchKey: TimeInterval { ProcessInfo.processInfo.systemUptime - lastSwitchKey }

    /// Call on the main thread whenever the session count changes.
    @MainActor
    public static func setActive(_ active: Bool) {
        enabled = active
        if !active {
            commandDown = false
            switching = false
            lastAppSwitch = -.infinity
            lastSwitchKey = -.infinity
        }
        if active && tap == nil { install() }
        if let tap { CGEvent.tapEnable(tap: tap, enable: active) }
    }

    @MainActor
    private static func install() {
        let types: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        // The annotated event includes the process receiving the mouse-down, even if the Dock auto-hides.
        guard let port = CGEvent.tapCreate(tap: .cgAnnotatedSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                           eventsOfInterest: mask, callback: callback, userInfo: nil) else { return }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        tap = port
    }

    private static let callback: CGEventTapCallBack = { _, type, event, _ in
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = InputMonitor.tap, enabled { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        // Physical iff not sourced by our own process (HID events carry 0, ours carry getpid()).
        guard event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else { return pass }
        if type == .leftMouseDown {
            let target = Int32(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID))
            let point = event.location
            let plain = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty
            MainActor.assumeIsolated {
                FocusGuard.shared.mouseDown(target: target, at: point, plain: plain)
            }
            return pass
        }
        if type == .flagsChanged {
            let down = event.flags.contains(.maskCommand)
            if commandDown && !down {
                lastSwitchKey = ProcessInfo.processInfo.systemUptime
                if switching { lastAppSwitch = lastSwitchKey }
                switching = false
            }
            commandDown = down
            return pass
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if code == 48 || code == 53 { MainActor.assumeIsolated { FocusGuard.shared.cancelClick() } }
        if type == .keyDown, code == 48, event.flags.contains(.maskCommand) {
            switching = true
            commandDown = true
            lastAppSwitch = ProcessInfo.processInfo.systemUptime
        } else if code == 53 { switching = false; lastAppSwitch = -.infinity }
        if type == .keyDown, !event.flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty || code == 36 || code == 76 {
            lastSwitchKey = ProcessInfo.processInfo.systemUptime
        }
        return pass
    }
}

/// Tier 3 of the presence ladder: a small ink pill with one short line, for rare moments the user caused
/// ("Paused", "Take 03 saved"). It appears at once (no entrance), holds ~0.8 s, then fades out
/// in 0.16 s; no focus. Small, just under the menu bar at the status item (menubar), 12 pt under the menu bar top-center
/// (banner); `ui.titleCards: "large"` shows a large card in the middle of the screen.
@MainActor
public final class TitleCard {
    public static let shared = TitleCard()
    let panel: NSPanel
    private var generation = 0

    private init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
    }

    public func show(_ title: String, surfaces: Surfaces = OverlayConfig.current().surfaces, hold: TimeInterval = 0.8) {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let screen else { return }
        let g = ScreenGeometry(screen)
        let (view, frame) = Self.make(title, surfaces: surfaces, screen: g,
                                      anchorX: StatusItemController.shared.anchorX(on: g))
        panel.contentView = view
        panel.setFrame(frame, display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: title, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        generation += 1
        let mine = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + hold + (surfaces.titleCardLarge ? 0.3 : 0)) { [self] in
            guard mine == generation else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.16
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
                panel.animator().alphaValue = 0
            }, completionHandler: { MainActor.assumeIsolated { if mine == self.generation { self.panel.orderOut(nil) } } })
        }
    }

    /// The card's view and its window frame on `screen` (also used offscreen by the UI demo).
    static func make(_ title: String, surfaces: Surfaces, screen g: ScreenGeometry,
                     anchorX: CGFloat? = nil) -> (NSView, CGRect) {
        let view = TitleCardView(title: title, large: surfaces.titleCardLarge)
        let frame = PresenceLayout.cardFrame(g, size: view.contentSize, placement: surfaces.titleCard, anchorX: anchorX)
        view.frame = CGRect(origin: .zero, size: frame.size)
        return (view, frame)
    }
}

/// The Other Mouse mark (stopped: hollow trailing pointer) and one short line in the UI face, white on an ink
/// capsule: the same quiet pill as the banner, so it is clear what stopped.
final class TitleCardView: NSView {
    let text: NSAttributedString, large: Bool
    private var height: CGFloat { large ? 44 : 28 }
    private var pad: CGFloat { large ? 20 : 12 }
    private var markSide: CGFloat { large ? 22 : 14 }
    private var gap: CGFloat { large ? 9 : 6 }
    private lazy var mark = Brand.markImage(.paused, side: markSide, onDark: true)

    init(title: String, large: Bool) {
        self.large = large
        text = NSAttributedString(string: title, attributes: [.font: Brand.text(large ? 19 : 12.5, .medium),
                                                              .foregroundColor: NSColor.white])
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { nil }

    var contentSize: CGSize { CGSize(width: markSide + gap + ceil(text.size().width) + 2 * pad - 2, height: height) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let r = bounds.height / 2
        ctx.addPath(CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil))
        ctx.setFillColor(Brand.ink.cgColor)
        ctx.fillPath()
        // A hairline keeps its edge on dark desktops.
        ctx.addPath(CGPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), cornerWidth: r, cornerHeight: r, transform: nil))
        ctx.setStrokeColor(CGColor(gray: 1, alpha: 0.12))
        ctx.setLineWidth(0.5)
        ctx.strokePath()
        let t = text.size()
        let x = pad - 2  // the mark's own box has air on its left
        mark.draw(in: CGRect(x: x, y: ((bounds.height - markSide) / 2).rounded(), width: markSide, height: markSide))
        text.draw(at: NSPoint(x: x + markSide + gap, y: ((bounds.height - t.height) / 2).rounded()))
    }
}

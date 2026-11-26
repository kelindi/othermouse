import AppKit
import CoreMedia
import QuartzCore
@preconcurrency import ScreenCaptureKit
import TCUActions
import TCUOverlay
import TCUProtocol

// The desk viewer's AppKit pieces: the strip buttons, the footer, the input view over the video, the desk stream,
// the key capture while the user controls a desk app, and the demo art.

// MARK: - Strip button

/// A quiet button for the fogged strip (white on the fog): an SF symbol, optionally with a short label as a hairline
/// capsule. 24 pt tall (the hit target), glyph 70 % white at rest and full on hover, a faint capsule fill on hover and a
/// stronger one while pressed. Layer-drawn, so offscreen snapshots show it.
final class StripButton: NSView {
    var onPress: (() -> Void)?
    var showsLabel = false { didSet { if showsLabel != oldValue { relayout() } } }
    private let plate = CALayer(), glyph = CALayer(), text = CATextLayer()
    private var symbol: String
    private var label: String?
    private var hovering = false, pressed = false

    static let height: CGFloat = 24
    private static let font = Brand.text(11.5, .medium)

    init(symbol: String, label: String?, help: String) {
        self.symbol = symbol
        self.label = label
        super.init(frame: CGRect(x: 0, y: 0, width: Self.height, height: Self.height))
        wantsLayer = true
        layer?.addSublayer(plate)
        layer?.addSublayer(glyph)
        layer?.addSublayer(text)
        plate.cornerCurve = .circular  // a true capsule (continuous corners flatten at radius h/2)
        text.alignmentMode = .left
        text.truncationMode = .none
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        configure(symbol: symbol, label: label, help: help, animated: false)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { nil }

    /// Width with the label: 8 + glyph 14 + 5 + text + 10 (a 24 pt capsule).
    var labelWidth: CGFloat {
        guard let label else { return Self.height }
        return ceil(8 + 14 + 5 + NSAttributedString(string: label, attributes: [.font: Self.font]).size().width + 10)
    }

    func configure(symbol: String, label: String?, help: String, animated: Bool) {
        if animated {
            let t = CATransition()
            t.type = .fade
            t.duration = 0.18
            t.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer?.add(t, forKey: "content")
        }
        self.symbol = symbol
        self.label = label
        toolTip = help.isEmpty ? nil : help
        setAccessibilityLabel(label ?? help)
        setAccessibilityHelp(help.isEmpty ? nil : help)
        relayout()
    }

    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); relayout() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); relayout() }

    private func relayout() {
        CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }
        let scale = window?.backingScaleFactor ?? 2
        let labelled = showsLabel && label != nil
        plate.frame = bounds
        plate.cornerRadius = bounds.height / 2
        plate.borderWidth = labelled ? 0.5 : 0
        plate.borderColor = CGColor(gray: 1, alpha: 0.28)
        let config = NSImage.SymbolConfiguration(pointSize: labelled ? 11 : 12.5, weight: .regular)
            .applying(.init(paletteColors: [.white]))
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        let gs = image?.size ?? .zero
        glyph.contents = image?.layerContents(forContentsScale: scale)
        glyph.contentsScale = scale
        let gx = labelled ? 8 : (bounds.width - gs.width) / 2
        glyph.frame = CGRect(x: gx.rounded(), y: ((bounds.height - gs.height) / 2).rounded(), width: gs.width, height: gs.height)
        text.isHidden = !labelled
        if labelled, let label {
            let s = NSAttributedString(string: label, attributes: [.font: Self.font, .foregroundColor: NSColor.white])
            let ts = s.size()
            text.string = s
            text.contentsScale = scale
            text.frame = CGRect(x: 8 + 14 + 5, y: ((bounds.height - ts.height) / 2).rounded(), width: ceil(ts.width) + 1, height: ceil(ts.height))
        }
        restyle()
    }

    private func restyle() {
        CATransaction.begin(); CATransaction.setAnimationDuration(0.12)
        let labelled = showsLabel && label != nil
        plate.backgroundColor = CGColor(gray: 1, alpha: pressed ? 0.26 : hovering ? 0.16 : labelled ? 0.08 : 0)
        glyph.opacity = hovering || pressed ? 1 : 0.78
        text.opacity = hovering || pressed ? 1 : 0.9
        CATransaction.commit()
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hovering = true; restyle() }
    override func mouseExited(with event: NSEvent) { hovering = false; pressed = false; restyle() }
    override func mouseDown(with event: NSEvent) { pressed = true; restyle() }
    override func mouseDragged(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if inside != pressed { pressed = inside; restyle() }
    }
    override func mouseUp(with event: NSEvent) {
        let fire = pressed && bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        restyle()
        if fire { onPress?() }
    }
    override func accessibilityPerformPress() -> Bool { onPress?(); return true }
}

/// The app name in the strip: mono 11, white, one line, cut with an ellipsis only when the strip is narrow (the strip
/// layout hides it before it gets shorter than a few characters). Layer-drawn like the buttons.
final class StripTitle: NSView {
    private let text = CATextLayer()
    var string = "" { didSet { if string != oldValue { relayout(); setAccessibilityLabel(string) } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(text)
        text.truncationMode = .end
        text.isWrapped = false
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }  // the strip drags the panel
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); relayout() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); relayout() }

    private var attributed: NSAttributedString {
        NSAttributedString(string: string, attributes: [.font: Brand.mono(11), .foregroundColor: NSColor.white])
    }
    /// The whole name's width (the strip shows it whole or not at all).
    var fullWidth: CGFloat { string.isEmpty ? 0 : attributed.size().width }

    private func relayout() {
        CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }
        let s = attributed
        let h = ceil(s.size().height)
        text.string = s
        text.contentsScale = window?.backingScaleFactor ?? 2
        text.frame = CGRect(x: 0, y: ((bounds.height - h) / 2).rounded(), width: bounds.width, height: h)
    }
}

// MARK: - Footer

/// The desk footer: a slim bar under the video, part of the card whenever the app is on its desk (so hovering never
/// shifts the video). It says what stepping in does and who has the mouse, and is itself the button: at rest a quiet
/// "Click to use it yourself"; on hover it firms up; while the user controls the app it turns violet with "You’re in
/// control · Esc to hand back" for as long as that lasts. The longest wording that fits is shown, down to a glyph and
/// one word on the smallest card.
final class DeskFooter: NSView {
    static let height: CGFloat = 26
    enum Look: Equatable { case rest, hover, controlling }
    var onPress: (() -> Void)?
    private(set) var look = Look.rest
    private var app = ""
    /// What it draws, hosted in the card's rounded clip (so the card keeps one outline); the view itself only takes
    /// the clicks, the tooltip and VoiceOver.
    let content = CALayer()
    private let plate = CALayer(), rule = CALayer(), glyph = CALayer(), text = CATextLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        content.addSublayer(plate)
        content.addSublayer(rule)
        content.addSublayer(glyph)
        content.addSublayer(text)
        text.truncationMode = .none
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func cursorUpdate(with event: NSEvent) { NSCursor.pointingHand.set() }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?() }
    }
    override func accessibilityPerformPress() -> Bool { onPress?(); return true }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); relayout(animated: false) }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); relayout(animated: false) }
    override var isHidden: Bool { didSet { content.isHidden = isHidden } }

    func set(_ look: Look, app: String, animated: Bool) {
        guard look != self.look || app != self.app else { return }
        self.look = look
        self.app = app
        toolTip = look == .controlling ? DeskText.inControlHelp(app) : DeskText.useItHelp(app)
        setAccessibilityLabel(look == .controlling ? DeskText.inControl[0] : DeskText.useIt[0])
        setAccessibilityHelp(toolTip)
        relayout(animated: animated)
    }

    private var dark: Bool { NSApp?.effectiveAppearance.isDark ?? false }

    private static let font = Brand.mono(10, .medium)
    static func words(_ look: Look) -> [String] { look == .controlling ? DeskText.inControl : DeskText.useIt }
    static func widths(_ look: Look) -> [CGFloat] {
        words(look).map { ceil(NSAttributedString(string: $0, attributes: [.font: font]).size().width) + 7 + 13 + 5 + 7 }
    }

    private func relayout(animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.15)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        defer { CATransaction.commit() }
        let scale = window?.backingScaleFactor ?? 2
        let violet = ViewerPanel.ringColor
        let bounds = CGRect(origin: .zero, size: self.bounds.size)
        let paper = dark ? Brand.paperDark : Brand.paper
        plate.frame = bounds
        plate.backgroundColor = look == .controlling ? violet : paper.cgColor
        rule.frame = CGRect(x: 0, y: bounds.height - 0.5, width: bounds.width, height: 0.5)
        rule.backgroundColor = look == .controlling ? CGColor(gray: 1, alpha: 0) : (dark ? Brand.ruleDark : Brand.rule).cgColor
        let fg: NSColor = look == .controlling ? .white
            : look == .hover ? (dark ? Brand.lightFG : Brand.inkFG).nsColor : (dark ? Brand.muted : Brand.soft).nsColor
        let words = Self.words(look)
        let pick = FooterLayout.choose(width: bounds.width, widths: Self.widths(look)) ?? words.count - 1
        let symbol = look == .controlling ? "escape" : "cursorarrow.click"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .medium).applying(.init(paletteColors: [fg])))
        let gs = image?.size ?? CGSize(width: 12, height: 12)
        let s = NSAttributedString(string: words[pick], attributes: [.font: Self.font, .foregroundColor: fg])
        let ts = s.size()
        let total = gs.width + 5 + ceil(ts.width)
        let x0 = ((bounds.width - total) / 2).rounded()
        glyph.contents = image?.layerContents(forContentsScale: scale)
        glyph.contentsScale = scale
        glyph.frame = CGRect(x: x0, y: ((bounds.height - gs.height) / 2).rounded(), width: gs.width, height: gs.height)
        text.string = s
        text.contentsScale = scale
        text.frame = CGRect(x: x0 + gs.width + 5, y: ((bounds.height - ts.height) / 2).rounded() - 0.5, width: ceil(ts.width) + 1,
                            height: ceil(ts.height))
    }
}

// MARK: - Input over the video

/// Sits over the video card. Not controlling: a click (no drag) takes control and a drag moves the panel, as dragging
/// the video always did. Controlling: clicks, drags, scrolls and moves go to the app (ViewerPanel.videoEvent). The
/// strip band at the top and the non-desk viewer pass straight through to the panel.
final class VideoInputView: NSView {
    weak var panel: ViewerPanel?
    private var down: NSEvent?
    private var movedPanel = false
    private var area: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Takes the video's clicks whenever the app can be controlled: not only after a hover-enter, which AppKit never
    /// sends when the card appears, grows or is re-laid out under a pointer that is already there.
    private var active: Bool { panel?.canControl == true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard active, let panel else { return nil }
        let p = convert(point, from: superview)
        guard bounds.contains(p), p.y < bounds.height - panel.stripHeight else { return nil }
        return self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }

    func updateCursor() { window?.invalidateCursorRects(for: self) }
    override func cursorUpdate(with event: NSEvent) {
        (panel?.isControlling == true ? NSCursor.arrow : NSCursor.pointingHand).set()
    }

    private var controlling: Bool { panel?.isControlling == true }
    private func point(_ e: NSEvent) -> CGPoint { convert(e.locationInWindow, from: nil) }

    /// Controlling: the event goes to the app (and `ended` closes a press). false: not controlling, the caller's turn.
    private func forward(_ e: NSEvent, ended: Bool = false) -> Bool {
        guard controlling else { return false }
        panel?.videoEvent(e, at: point(e))
        if ended { panel?.pressEnded() }
        return true
    }

    override func mouseDown(with e: NSEvent) {
        if forward(e) { return }
        down = e
        movedPanel = false
    }
    override func mouseDragged(with e: NSEvent) {
        if forward(e) { return }
        guard let down, !movedPanel else { return }
        let a = down.locationInWindow, b = e.locationInWindow
        if hypot(b.x - a.x, b.y - a.y) > 3 { movedPanel = true; window?.performDrag(with: down) }
    }
    override func mouseUp(with e: NSEvent) {
        if forward(e, ended: true) { return }
        defer { down = nil }
        if down != nil, !movedPanel { panel?.videoClicked() }
    }
    override func rightMouseDown(with e: NSEvent) { if !forward(e) { panel?.videoClicked() } }
    override func rightMouseDragged(with e: NSEvent) { _ = forward(e) }
    override func rightMouseUp(with e: NSEvent) { _ = forward(e, ended: true) }
    override func otherMouseDown(with e: NSEvent) { _ = forward(e) }
    override func otherMouseDragged(with e: NSEvent) { _ = forward(e) }
    override func otherMouseUp(with e: NSEvent) { _ = forward(e, ended: true) }
    override func scrollWheel(with e: NSEvent) { _ = forward(e) }
    override func mouseMoved(with e: NSEvent) { if !forward(e) { panel?.pointerIsOver() } }
}

// MARK: - Desk stream

/// One SCStream of a desk display, filtered to the desk apps' windows (their menus and sheets included; never the
/// desk's wallpaper or menu bar) and cropped to `crop` (display-local points). ≤ 30 fps; a desk with nothing moving
/// sends no frames, and the video keeps its last one.
@MainActor final class DeskStream {
    let displayID: CGDirectDisplayID
    let pids: Set<Int32>
    private(set) var crop: CGRect
    private var size: CGSize
    private var stream: SCStream?
    private let sink: FrameSink
    private var stopped = false

    init(displayID: CGDirectDisplayID, pids: Set<Int32>, crop: CGRect, size: CGSize,
         onFrame: @escaping @MainActor (IOSurface) -> Void) {
        self.displayID = displayID
        self.pids = pids
        self.crop = crop
        self.size = size
        sink = FrameSink(onFrame)
        Task { @MainActor in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                guard !stopped, let display = content.displays.first(where: { $0.displayID == displayID }) else { return }
                let apps = content.applications.filter { pids.contains($0.processID) }
                let filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
                let s = SCStream(filter: filter, configuration: configuration(), delegate: nil)
                try s.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.queue)
                try await s.startCapture()
                if stopped { try? await s.stopCapture() } else { stream = s }
            } catch {
                FileHandle.standardError.write(Data("tcu viewer: desk stream for display \(displayID) failed: \(error)\n".utf8))
            }
        }
    }

    private func configuration() -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = crop
        cfg.width = Int(size.width); cfg.height = Int(size.height)
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.backgroundColor = .clear
        cfg.showsCursor = false
        cfg.queueDepth = 4
        cfg.scalesToFit = true
        cfg.preservesAspectRatio = true
        cfg.ignoreShadowsDisplay = true
        return cfg
    }

    /// The windows moved or the viewer resized: a new crop / size for the running stream.
    func update(crop: CGRect, size: CGSize) {
        guard crop != self.crop || size != self.size else { return }
        self.crop = crop
        self.size = size
        guard let stream else { return }
        let cfg = configuration()
        Task { try? await stream.updateConfiguration(cfg) }
    }

    func stop() {
        stopped = true
        if let s = stream { Task { try? await s.stopCapture() } }
        stream = nil
    }
}

// MARK: - Keys while controlling

/// While the user controls a desk app: a session event tap (on its own thread, ahead of every app) takes the user's
/// keys and posts them to the app instead, so nothing reaches the user's front app. Esc is the exception: swallowed,
/// it releases control (`onEscape`) and goes nowhere else, so it neither reaches the app nor stops agents (InputMonitor
/// never sees it). ⌘Tab, ⌘Space and ⌘` still switch: they pass through and release control. Modifier changes reach
/// both, so nothing is left held down anywhere.
final class KeyCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var pid: Int32 = 0
    private var onEscape: (@MainActor () -> Void)?
    /// After an Esc release: its key-up is swallowed too.
    private var eatEscapeUp = false

    var isInstalled: Bool { lock.withLock { tap != nil && pid != 0 } }

    var target: Int32 {
        get { lock.withLock { pid } }
        set { lock.withLock { pid = newValue } }
    }

    /// What the tap does with a key event while active. Pure (unit-tested).
    enum Route: Equatable { case forward, release, releaseAndPass, pass }
    static func route(type: CGEventType, keyCode: Int64, flags: CGEventFlags) -> Route {
        if type == .flagsChanged { return .pass }  // forwarded as well (see callback)
        let command = flags.contains(.maskCommand)
        let mods = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        if keyCode == 53, mods.isEmpty { return .release }
        if command, [48, 49, 50].contains(keyCode) { return .releaseAndPass }  // ⌘Tab, ⌘Space, ⌘`
        return .forward
    }

    @MainActor func start(target pid: Int32, onEscape: @escaping @MainActor () -> Void) {
        lock.withLock { self.pid = pid; self.onEscape = onEscape; eatEscapeUp = false }
        guard lock.withLock({ tap == nil }) else { return }
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask, callback: Self.callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            FileHandle.standardError.write(Data("tcu viewer: no key tap; typing stays with the front app\n".utf8))
            return
        }
        lock.withLock { tap = port }
        CFRunLoopAddSource(Self.thread, CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        CFRunLoopWakeUp(Self.thread)
    }

    /// Releases the keyboard (after a short grace that swallows the releasing Esc's key-up).
    @MainActor func stop() {
        lock.withLock { pid = 0; onEscape = nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [self] in
            let port = lock.withLock { () -> CFMachPort? in
                guard pid == 0 else { return nil }  // controlling again
                defer { tap = nil; eatEscapeUp = false }
                return tap
            }
            guard let port else { return }
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
    }

    private static let callback: CGEventTapCallBack = { _, type, event, info in
        let pass = Unmanaged.passUnretained(event)
        guard let info else { return pass }
        let me = Unmanaged<KeyCapture>.fromOpaque(info).takeUnretainedValue()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = me.lock.withLock({ me.tap }) { CGEvent.tapEnable(tap: port, enable: true) }
            return pass
        }
        // No own-pid exception: what this process forwards goes to the app with CGEventPostToPid and never passes here.
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let (pid, onEscape, eatUp) = me.lock.withLock { (me.pid, me.onEscape, me.eatEscapeUp) }
        guard pid != 0 else {
            if eatUp, type == .keyUp, code == 53 { me.lock.withLock { me.eatEscapeUp = false }; return nil }
            return pass
        }
        switch route(type: type, keyCode: code, flags: event.flags) {
        case .pass:
            UserInput.key(event, pid: pid)
            return pass
        case .release:
            if type == .keyDown {
                me.lock.withLock { me.eatEscapeUp = true }
                if let onEscape { DispatchQueue.main.async { MainActor.assumeIsolated { onEscape() } } }
            }
            return nil
        case .releaseAndPass:
            if type == .keyDown, let onEscape { DispatchQueue.main.async { MainActor.assumeIsolated { onEscape() } } }
            return pass
        case .forward:
            UserInput.key(event, pid: pid)
            return nil
        }
    }

    nonisolated(unsafe) private static let thread: CFRunLoop = {
        let ready = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var loop: CFRunLoop!
        let t = Thread {
            loop = CFRunLoopGetCurrent()
            var ctx = CFRunLoopSourceContext()
            CFRunLoopAddSource(loop, CFRunLoopSourceCreate(nil, 0, &ctx), .commonModes)  // keeps the loop alive
            ready.signal()
            CFRunLoopRun()
        }
        t.name = "tcu.desk.keys"
        t.start()
        ready.wait()
        return loop
    }()
}

// MARK: - Demo art (UI demo only)

/// Stand-ins for a desk app's live video in the offscreen demo, light and dark like the real apps.
enum DemoArt {
    enum Scene { case calculator, dictionary, twoWindows }

    static func image(_ scene: Scene, dark: Bool) -> NSImage {
        switch scene {
        case .calculator: calculator(dark: dark)
        case .dictionary: dictionary(dark: dark)
        case .twoWindows: twoWindows(dark: dark)
        }
    }

    private static func window(_ r: NSRect, dark: Bool, title: String?, body: (NSRect) -> Void) {
        let shape = NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10)
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        (dark ? NSColor(white: 0.17, alpha: 1) : NSColor(white: 0.97, alpha: 1)).setFill()
        r.fill()
        body(r)
        // Traffic lights.
        for (i, c) in [NSColor.systemRed, .systemYellow, .systemGreen].enumerated() {
            c.withAlphaComponent(0.9).setFill()
            NSBezierPath(ovalIn: NSRect(x: r.minX + 12 + CGFloat(i) * 20, y: r.minY + 12, width: 12, height: 12)).fill()
        }
        if let title {
            let t = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                                                                   .foregroundColor: dark ? NSColor(white: 0.85, alpha: 1) : NSColor(white: 0.25, alpha: 1)])
            t.draw(at: NSPoint(x: r.midX - t.size().width / 2, y: r.minY + 9))
        }
        NSGraphicsContext.restoreGraphicsState()
        (dark ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.14)).setStroke()
        shape.lineWidth = 1
        shape.stroke()
    }

    static func calculator(dark: Bool) -> NSImage {
        NSImage(size: NSSize(width: 232, height: 408), flipped: true) { r in
            window(r, dark: true, title: nil) { r in
                NSColor(white: 0.16, alpha: 1).setFill(); r.fill()
                let d = NSAttributedString(string: "1,337", attributes: [.font: NSFont.systemFont(ofSize: 52, weight: .light),
                                                                         .foregroundColor: NSColor.white])
                d.draw(at: NSPoint(x: r.maxX - 16 - d.size().width, y: 46))
                let keys = [["AC", "+/-", "%", "÷"], ["7", "8", "9", "×"], ["4", "5", "6", "−"], ["1", "2", "3", "+"], ["0", "", ".", "="]]
                let side: CGFloat = 46, gap: CGFloat = 8, x0: CGFloat = 12, y0: CGFloat = 128
                for (row, line) in keys.enumerated() {
                    for (col, k) in line.enumerated() where !(row == 4 && col == 1) {
                        let wide = row == 4 && col == 0
                        let rect = NSRect(x: x0 + CGFloat(col) * (side + gap), y: y0 + CGFloat(row) * (side + gap),
                                          width: wide ? side * 2 + gap : side, height: side)
                        let op = col == 3, top = row == 0 && col < 3
                        (op ? NSColor.systemOrange : top ? NSColor(white: 0.36, alpha: 1) : NSColor(white: 0.24, alpha: 1)).setFill()
                        NSBezierPath(roundedRect: rect, xRadius: side / 2, yRadius: side / 2).fill()
                        let t = NSAttributedString(string: k, attributes: [.font: NSFont.systemFont(ofSize: 20, weight: .regular),
                                                                           .foregroundColor: NSColor.white])
                        let ts = t.size()
                        t.draw(at: NSPoint(x: wide ? rect.minX + 18 : rect.midX - ts.width / 2, y: rect.midY - ts.height / 2))
                    }
                }
            }
            return true
        }
    }

    static func dictionary(dark: Bool) -> NSImage {
        NSImage(size: NSSize(width: 560, height: 380), flipped: true) { r in
            window(r, dark: dark, title: "desk") { r in
                (dark ? NSColor(white: 0.21, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
                NSRect(x: r.minX, y: r.minY, width: 160, height: r.height).fill()
                let fg = dark ? NSColor(white: 0.9, alpha: 1) : NSColor(white: 0.1, alpha: 1)
                let soft = dark ? NSColor(white: 0.6, alpha: 1) : NSColor(white: 0.45, alpha: 1)
                for (i, w) in ["desk", "deskill", "desktop", "desk job", "desk lamp"].enumerated() {
                    if i == 0 { NSColor.controlAccentColor.withAlphaComponent(0.85).setFill()
                        NSBezierPath(roundedRect: NSRect(x: 8, y: 46, width: 144, height: 22), xRadius: 5, yRadius: 5).fill() }
                    NSAttributedString(string: w, attributes: [.font: NSFont.systemFont(ofSize: 12),
                                                               .foregroundColor: i == 0 ? NSColor.white : fg])
                        .draw(at: NSPoint(x: 18, y: 49 + CGFloat(i) * 26))
                }
                NSAttributedString(string: "desk", attributes: [.font: NSFont(name: "Georgia-Bold", size: 30) ?? .boldSystemFont(ofSize: 30),
                                                                .foregroundColor: fg]).draw(at: NSPoint(x: 184, y: 48))
                NSAttributedString(string: "| desk |  noun", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: soft])
                    .draw(at: NSPoint(x: 186, y: 92))
                let body = "a piece of furniture with a flat or sloped surface and typically with drawers, at which one can read, write, or do other work."
                NSAttributedString(string: body, attributes: [.font: NSFont(name: "Georgia", size: 14) ?? .systemFont(ofSize: 14),
                                                              .foregroundColor: fg])
                    .draw(in: NSRect(x: 184, y: 122, width: 350, height: 120))
                (dark ? NSColor(white: 1, alpha: 0.1) : NSColor(white: 0, alpha: 0.08)).setFill()
                for i in 0..<4 { NSRect(x: 184, y: 230 + CGFloat(i) * 22, width: CGFloat(320 - i * 40), height: 9).fill() }
            }
            return true
        }
    }

    /// The agent's two windows on its desk, composited over transparency like the desk stream (the card shows through).
    static func twoWindows(dark: Bool) -> NSImage {
        let calc = calculator(dark: dark), dict = dictionary(dark: dark)
        return NSImage(size: NSSize(width: 760, height: 502), flipped: true) { _ in  // DeskViewContent's margins
            dict.draw(in: NSRect(x: 16, y: 48, width: 560, height: 380))
            calc.draw(in: NSRect(x: 512, y: 78, width: 232, height: 408))
            return true
        }
    }

    /// The states side by side with their names (mono), on the demo desk color.
    static func sheet(_ tiles: [(String, NSImage)], dark: Bool) -> Data? {
        guard !tiles.isEmpty else { return nil }
        let gap: CGFloat = 8, label: CGFloat = 22
        let w = tiles.reduce(gap) { $0 + $1.1.size.width / 2 + gap }
        let h = (tiles.map { $0.1.size.height / 2 }.max() ?? 0) + label + gap
        let image = NSImage(size: NSSize(width: w, height: h), flipped: true) { r in
            (dark ? RGBA(hex: "#2b2d31")! : RGBA(hex: "#e6e8ec")!).nsColor.setFill(); r.fill()
            var x = gap
            for (name, img) in tiles {
                NSAttributedString(string: name, attributes: [.font: Brand.mono(10), .foregroundColor: dark ? NSColor(white: 0.7, alpha: 1) : NSColor(white: 0.35, alpha: 1)])
                    .draw(at: NSPoint(x: x + 24, y: 6))
                img.draw(in: NSRect(x: x, y: label, width: img.size.width / 2, height: img.size.height / 2))
                x += img.size.width / 2 + gap
            }
            return true
        }
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}

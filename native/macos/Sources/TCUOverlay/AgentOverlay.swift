import AppKit
import TCUProtocol
import QuartzCore

/// Drives the agent cursor, lens and banner from `AgentActivityHub` events.
public final class AgentOverlay: AgentActivityObserver, @unchecked Sendable {
    public static let shared = AgentOverlay()

    @MainActor private lazy var cursor = AgentCursor()
    @MainActor private lazy var lens = Lens()
    @MainActor private lazy var banner = Banner()
    @MainActor private var sessions: Set<Int32> = []
    @MainActor private var lastApp: AppRef?
    @MainActor private var machine = AgentStateMachine()
    @MainActor private var stateTimer: Timer?
    @MainActor private var config: OverlayConfig { OverlayConfig.current() }

    public init() {}

    /// Window numbers of every overlay window (excluded from hit tests and our own captures).
    @MainActor public var windowNumbers: Set<Int> {
        [cursor.window.windowNumber, lens.window.windowNumber, banner.window.windowNumber]
    }

    @MainActor public func handle(_ event: AgentActivityEvent) async {
        machine.apply(event, at: CACurrentMediaTime())
        updateState()
        switch event {
        case .sessionStarted(let app), .observed(let app):
            begin(app)
        case .willAct(let app, let kind, let point, let clicks):
            begin(app)
            guard let point else { return }
            let config = self.config
            guard config.cursor.enabled, let target = WindowInfo.window(of: app, containing: point), target.onScreen else {
                cursor.hide(); return  // other Space / minimized: viewer covers it
            }
            await cursor.move(to: point, target: target, pid: app.pid, config: config, ours: windowNumbers)
            switch kind {
            case "click":
                if config.click.press { cursor.press(count: clicks, scale: config.click.pressScale) }
                if config.click.ripple { lens.play(at: point, target: target, config: config, ours: windowNumbers) }
            case "scroll", "drag":
                if config.click.ripple { lens.play(at: point, target: target, config: config, ours: windowNumbers) }
            default: break
            }
        case .didAct(let app, let kind, let point):
            // A drag reports its end point here; glide there and mark it.
            let config = self.config
            guard kind == "drag", config.cursor.enabled, let point, let target = WindowInfo.window(of: app, containing: point),
                  target.onScreen else { return }
            await cursor.move(to: point, target: target, pid: app.pid, config: config, ours: windowNumbers)
            if config.click.ripple { lens.play(at: point, target: target, config: config, ours: windowNumbers) }
        case .sessionEnded(let app):
            // After Esc the set is already empty: leave the delayed hide below in charge.
            if sessions.remove(app.pid) != nil, sessions.isEmpty { endAll() }
        case .stoppedByUser:
            // Let the hollow "stopped" pointer register before the cursor fades.
            sessions.removeAll()
            banner.hide(after: 0.3)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                MainActor.assumeIsolated { if self?.sessions.isEmpty == true { self?.cursor.hide() } }
            }
        case .turnEnded:
            sessions.removeAll()
            endAll()
        case .actionFailed:
            break  // state only (updateState above)
        }
    }

    /// Pushes the current agent state to the cursor's trailing pointer and the feed, and re-arms a timer for the
    /// next timed change (error or acting hold running out).
    @MainActor private func updateState() {
        let now = CACurrentMediaTime()
        let state = machine.state(at: now)
        cursor.setTrail(config.trailPaint(state, session: machine.session))
        banner.setState(state)
        AgentStateFeed.shared.publish(state)
        stateTimer?.invalidate()
        stateTimer = machine.nextChange(after: now).map { next in
            Timer.scheduledTimer(withTimeInterval: next - now + 0.005, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateState() }
            }
        }
    }

    /// `ConfigFile.didChange`: restyle what is on screen now instead of at the next activity event.
    @MainActor public func configChanged() {
        cursor.refresh(config)
        updateState()
        if !sessions.isEmpty, let lastApp { showPresence(for: lastApp) }
    }

    @MainActor private func begin(_ app: AppRef) {
        sessions.insert(app.pid)
        lastApp = app
        showPresence(for: app)
    }

    /// The presence surface for `overlay.presence`: the banner (`menubar`: nothing but the status item).
    @MainActor private func showPresence(for app: AppRef) {
        let config = self.config, surfaces = config.surfaces
        let state = machine.state(at: CACurrentMediaTime())
        let frame = WindowInfo.window(of: app, containing: nil)?.bounds
        // A desk app's window is on a display nobody looks at: the banner goes to the user's (main) display.
        let screen = frame.flatMap { f in DeskDisplay.contains(CGPoint(x: f.midX, y: f.midY)) ? nil : Screens.screen(containing: CGPoint(x: f.midX, y: f.midY)) }
        if surfaces.banner { banner.show(config: config, state: state, on: screen) } else { banner.hide(after: 0) }
    }

    @MainActor private func endAll() {
        banner.hide(after: 0.3)
        cursor.hide()
    }
}

/// Where the agent cursor is, for the PiP viewer. Published on every animation frame.
@MainActor public final class AgentCursorFeed {
    public static let shared = AgentCursorFeed()
    public struct State: Equatable, Sendable {
        /// Hotspot in global top-left screen points.
        public var point: CGPoint
        public var pid: Int32
        public var pose: CursorPose
        /// Current press scale (1 = released).
        public var press: CGFloat
        public var config: OverlayConfig
        /// The `two` style's trailing pointer.
        public var trail: TrailPaint
    }
    public private(set) var state: State?
    private var observers: [(State?) -> Void] = []
    public func observe(_ f: @escaping (State?) -> Void) { observers.append(f) }
    func publish(_ s: State?) {
        guard s != state else { return }
        state = s
        for f in observers { f(s) }
    }
}

// MARK: - Screen geometry and window lookup

@MainActor enum Screens {
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }
    /// Global top-left point → Cocoa (bottom-left of the primary screen).
    static func cocoa(_ p: CGPoint) -> NSPoint { NSPoint(x: p.x, y: primaryHeight - p.y) }
    /// A Cocoa screen rect in global top-left coordinates.
    static func topLeft(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height) }
    static func screen(containing p: CGPoint) -> NSScreen? {
        let c = cocoa(p)
        return NSScreen.screens.first { NSMouseInRect(c, $0.frame, false) } ?? NSScreen.main
    }
}

struct WindowEntry: Sendable {
    var id: CGWindowID, pid: Int32, bounds: CGRect, layer: Int, onScreen: Bool
}

enum WindowInfo {
    static func list(_ options: CGWindowListOption, _ relativeTo: CGWindowID = kCGNullWindowID) -> [WindowEntry] {
        let raw = CGWindowListCopyWindowInfo(options, relativeTo) as? [[String: Any]] ?? []
        return raw.compactMap { d in
            guard let id = d[kCGWindowNumber as String] as? CGWindowID, let pid = d[kCGWindowOwnerPID as String] as? Int32,
                  let b = d[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: b) else { return nil }
            return WindowEntry(id: id, pid: pid, bounds: bounds, layer: d[kCGWindowLayer as String] as? Int ?? 0,
                               onScreen: d[kCGWindowIsOnscreen as String] as? Bool ?? false)
        }
    }

    static func entry(_ id: CGWindowID) -> WindowEntry? { list(.optionIncludingWindow, id).first }

    /// The window the action targets (`app.windowID`), else the app's main window.
    static func window(of app: AppRef, containing point: CGPoint?) -> WindowEntry? {
        app.windowID.flatMap(entry) ?? mainWindow(of: app.pid, containing: point)
    }

    /// The app's frontmost normal window, preferring one that contains `point`.
    static func mainWindow(of pid: Int32, containing point: CGPoint?) -> WindowEntry? {
        let mine = list(.optionAll).filter { $0.pid == pid && $0.layer == 0 && $0.bounds.width > 40 && $0.bounds.height > 40 }
        if let point, let hit = mine.first(where: { $0.onScreen && $0.bounds.contains(point) }) { return hit }
        return mine.first(where: \.onScreen) ?? mine.first
    }
}

/// Level juggling: above everything when the target app owns the topmost
/// window at the point, else at normal level directly above the target window so whatever covers the
/// target also covers the overlay.
@MainActor func orderAbove(_ w: NSWindow, target: WindowEntry, at p: CGPoint, ours: Set<Int>) {
    var below = 0, top = 0
    for _ in 0..<8 {
        top = NSWindow.windowNumber(at: Screens.cocoa(p), belowWindowWithWindowNumber: below)
        guard ours.contains(top) else { break }
        below = top
    }
    if top == Int(target.id) || (top > 0 && WindowInfo.entry(CGWindowID(top))?.pid == target.pid) {
        w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
        w.orderFrontRegardless()
    } else {
        w.level = .normal
        w.order(.above, relativeTo: Int(target.id))
    }
}

/// Borderless, transparent, click-through panel that never activates us or becomes key.
public final class OverlayPanel: NSPanel {
    public init(size: CGSize, clickThrough: Bool = true) {
        super.init(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = clickThrough
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        contentView = NSView(frame: CGRect(origin: .zero, size: size))
        contentView?.wantsLayer = true
    }
    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }
}

// MARK: - Agent cursor

/// The cursor artwork as a layer tree whose origin is the hotspot (y-down): the fog halo under the
/// arrow, a pose layer (rotation/stretch while moving) and a press layer that scales about a pivot near
/// the tip. For the `two` style the press layer holds the trailing pointer (solid and hollow, crossfaded) behind
/// the front one, so motion and press move the whole group. Shared by the on-screen cursor, the PiP viewer
/// and the Settings preview.
public final class CursorLayer: CALayer, @unchecked Sendable {
    private let fog = CALayer(), pose = CALayer(), pressLayer = CALayer(), shape = CAShapeLayer()
    private let trail = CAShapeLayer(), trailHollow = CAShapeLayer()
    private var key: String?
    public private(set) var pressScale: CGFloat = 1
    public private(set) var trailPaint = TrailPaint.solid(OverlayConfig.TrailColors().acting)

    public override init() {
        super.init()
        isGeometryFlipped = true
        bounds = .zero
        for l in [fog, pose, pressLayer, shape, trail, trailHollow] as [CALayer] {
            l.actions = ["position": NSNull(), "bounds": NSNull(), "transform": NSNull(), "contents": NSNull(), "path": NSNull()]
        }
        addSublayer(fog)
        addSublayer(pose)
        pose.addSublayer(pressLayer)
        for l in [trail, trailHollow, shape] { pressLayer.addSublayer(l); l.lineJoin = .round }
    }
    public override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    /// Rebuilds the artwork when the config, appearance, size or backing scale changed.
    public func apply(_ config: OverlayConfig, size s: CGFloat = 1, contentsScale cs: CGFloat, dark: Bool) {
        let c = config.cursor
        let k = "\(c)\(config.accentColor)\(s)\(cs)\(dark)"
        guard k != key else { return }
        key = k
        CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }
        let scale = CGFloat(c.scale) * s
        contentsScale = cs
        let outline = CGFloat(c.outlineWidth) * scale
        var front: CGPath, back: CGPath?, hollow: CGPath?
        if c.style == .two {
            // Cut the trailing pointer so the clear space between the two outlines is `gap` units:
            // each centered outline takes outline/2 of it.
            let u = Artwork.twoUnit * scale
            let mark = Artwork.mark(clearance: CGFloat(c.gap) + outline / u)
            var t = CGAffineTransform(scaleX: u, y: u)
            front = mark.front.copy(using: &t)!
            back = mark.trail.copy(using: &t)!
            hollow = Artwork.innerRing(mark.trail, width: 2.4).copy(using: &t)!
        } else {
            var t = CGAffineTransform(scaleX: scale, y: scale)
            front = Artwork.cursorPath(c.style).copy(using: &t)!
        }
        let box = back.map { front.boundingBox.union($0.boundingBox) } ?? front.boundingBox
        // Fog: an image 4 × radius square centered on the hotspot (on the mark's middle for `two`, which
        // reaches down-right of its tip); it shrinks toward its upper-left quarter point when pressed.
        if c.fog, let img = Artwork.fog(radius: c.fogRadius, opacity: c.fogOpacity, scale: cs * scale) {
            let side = CGFloat(c.fogRadius) * 4 * scale
            fog.contents = img
            fog.contentsScale = cs
            fog.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            fog.anchorPoint = CGPoint(x: 0.25, y: 0.25)
            let center = back == nil ? .zero : CGPoint(x: box.midX, y: box.midY)
            fog.position = CGPoint(x: center.x - side / 4, y: center.y - side / 4)
            fog.isHidden = false
        } else { fog.contents = nil; fog.isHidden = true }
        // Press pivot: 10 % into the shape's box from its top-left, i.e. near the tip.
        pressLayer.bounds = CGRect(origin: .zero, size: box.size)
        pressLayer.anchorPoint = CGPoint(x: 0.1, y: 0.1)
        pressLayer.position = CGPoint(x: box.minX + box.width * 0.1, y: box.minY + box.height * 0.1)
        var shift = CGAffineTransform(translationX: -box.minX, y: -box.minY)
        shape.path = front.copy(using: &shift)
        trail.path = back?.copy(using: &shift)
        trailHollow.path = hollow?.copy(using: &shift)
        trail.isHidden = back == nil
        trailHollow.isHidden = back == nil
        // `cursor.color` wins; else the graphite for `classic` with `fill: auto`, else the legacy fill / accent.
        let fill = c.color == nil && c.fill == .auto && c.style == .classic ? Artwork.autoFill(dark: dark) : config.agentColor
        shape.fillColor = fill.cgColor
        trailHollow.fillColor = c.trailColors.acting.cgColor
        for l in [shape, trail, trailHollow] {
            l.strokeColor = c.outline.cgColor
            l.lineWidth = outline
            l.contentsScale = cs
            // Without the fog, a soft shadow keeps the cursor legible.
            l.shadowOpacity = c.fog ? 0 : 0.35
            l.shadowRadius = 2 * scale
            l.shadowOffset = CGSize(width: 0, height: 1)
            l.shadowColor = CGColor(gray: 0, alpha: 1)
        }
        paintTrail()
    }

    /// The trailing pointer's color, or hollow; crossfades over 150 ms unless `animated` is false (Reduce Motion).
    public func setTrail(_ paint: TrailPaint, animated: Bool) {
        guard paint != trailPaint else { return }
        trailPaint = paint
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.15)
        paintTrail()
        CATransaction.commit()
    }

    private func paintTrail() {
        switch trailPaint {
        case .solid(let color): trail.fillColor = color.cgColor; trail.opacity = 1; trailHollow.opacity = 0
        case .hollow: trail.opacity = 0; trailHollow.opacity = 1
        }
    }

    /// Offsets the trailing pointer by `v` (screen points, y down) in the current pose, so it can lag a few
    /// points behind a glide; `.zero` puts it exactly at its place in the mark.
    public func setTrailLag(_ v: CGVector, pose p: CursorPose) {
        let local = CGPoint(x: v.dx, y: v.dy).applying(p.transform.inverted())
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for l in [trail, trailHollow] { l.setAffineTransform(CGAffineTransform(translationX: local.x, y: local.y)) }
        CATransaction.commit()
    }

    public func setPose(_ p: CursorPose) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        pose.setAffineTransform(p.transform)
        CATransaction.commit()
    }

    /// Press: `isPressed` drives a spring (mass 1, stiffness 400, damping 33 → response 0.314 s,
    /// ζ 0.825) to the press scale and back; fog and arrow scale together. One press per click, held
    /// 90 ms, at double-click pace (0.2 s apart). Sampled into one keyframe animation.
    public func press(count: Int, scale: CGFloat) {
        let a = CAKeyframeAnimation(keyPath: "transform.scale")
        (a.values, a.duration) = Self.pressCurve(count: count, scale: Double(scale))
        a.calculationMode = .linear
        for l in [pressLayer, fog] { l.add(a, forKey: "press") }
    }

    /// Scale samples at 120 Hz for `count` presses, and their total duration.
    static func pressCurve(count: Int, scale: Double) -> ([Double], Double) {
        let spring = Spring(response: 2 * .pi / 20, dampingFraction: 33 / 40)
        let hold = 0.09, gap = 0.2, n = max(1, count)
        let total = gap * Double(n - 1) + hold + spring.settleTime(epsilon: 0.002)
        var values: [Double] = [], from = 1.0, to = 1.0, segStart = 0.0
        var events = (0..<n).flatMap { i in [(gap * Double(i), scale), (gap * Double(i) + hold, 1.0)] }
        for f in 0...Int(total * 120) {
            let t = Double(f) / 120
            while let e = events.first, t >= e.0 {
                from = from + (to - from) * spring.value(at: e.0 - segStart)
                to = e.1; segStart = e.0
                events.removeFirst()
            }
            values.append(from + (to - from) * spring.value(at: t - segStart))
        }
        return (values, total)
    }

    public func setPress(_ v: CGFloat, animated: Bool = false) {
        pressScale = v
        for l in [pressLayer, fog] { l.removeAnimation(forKey: "press"); l.setValue(v, forKeyPath: "transform.scale") }
    }

    /// Current (animated) press scale.
    public var currentPress: CGFloat {
        (pressLayer.presentation()?.value(forKeyPath: "transform.scale") as? CGFloat) ?? pressScale
    }
}

@MainActor final class AgentCursor: NSObject {
    private(set) var window = OverlayPanel(size: CGSize(width: Artwork.canvas, height: Artwork.canvas))
    private let art = CursorLayer()
    private var link: CADisplayLink?
    private var glide: Glide?
    private var position: CGPoint?
    private var velocity = CGVector.zero
    private var poseNow = CursorPose.rest
    private var lastTick = (t: 0.0, p: CGPoint.zero)
    private var target: WindowEntry?
    private var pid: Int32 = 0
    private var config = OverlayConfig()
    private var ours: Set<Int> = []
    private var levelTimer: Timer?
    private var side: CGFloat = Artwork.canvas
    private var trail = TrailPaint.solid(OverlayConfig.TrailColors().acting)
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    override init() {
        super.init()
        window.contentView!.layer!.addSublayer(art)
        window.alphaValue = 0
        let link = window.contentView!.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        link.isPaused = true
        self.link = link
    }

    private func applyConfig(_ c: OverlayConfig) {
        config = c
        let scale = window.screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        art.apply(c, contentsScale: scale, dark: dark)
        let s = (Artwork.canvas * CGFloat(c.cursor.scale)).rounded()
        if s != side {
            side = s
            window.setContentSize(CGSize(width: s, height: s))
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        art.position = CGPoint(x: side / 2, y: side / 2)
        CATransaction.commit()
    }

    /// Applies a changed config to the visible cursor (Settings edits while a session runs).
    func refresh(_ c: OverlayConfig) {
        guard window.isVisible, let p = position else { return }
        guard c.cursor.enabled else { hide(); return }
        applyConfig(c)
        place(p)
        publish()
    }

    /// Glides to `point` (global, top-left) and returns once it is close enough to act (99.5 %
    /// progress or within 3.157 pt), at most `motion.maxWaitMs` later; the rest settles after the action.
    func move(to point: CGPoint, target: WindowEntry, pid: Int32, config: OverlayConfig, ours: Set<Int>) async {
        self.target = target
        self.pid = pid
        self.ours = ours
        applyConfig(config)
        let now = CACurrentMediaTime()
        // Another display (a desk app's, or back): appear there instead of gliding across the corner a desk touches.
        let otherDisplay = position.map { DeskDisplay.display(at: $0) != DeskDisplay.display(at: point) } ?? false
        if position == nil || window.alphaValue < 0.01 || !window.isVisible || otherDisplay { appear(near: point) }
        glide = Glide(from: position!, to: point, velocity: velocity, now: now, config: config.motion,
                      bounds: Screens.screen(containing: point).map { Screens.topLeft($0.frame) })
        orderAbove(window, target: target, at: point, ours: ours)
        startLevelTimer()
        lastTick = (now, position!)
        link?.isPaused = false
        let budget = config.motion.maxWaitMs / 1000
        while let g = glide, !g.arrived(at: CACurrentMediaTime()), CACurrentMediaTime() - now < budget {
            try? await Task.sleep(for: .milliseconds(8))
        }
    }

    func setTrail(_ paint: TrailPaint) {
        guard paint != trail else { return }
        trail = paint
        art.setTrail(paint, animated: !reduceMotion && window.isVisible)
        publish()
    }

    func press(count: Int = 1, scale: Double) {
        art.press(count: count, scale: CGFloat(scale))
        // Keep the viewer's copy pressing too.
        for t in stride(from: 0.0, through: 0.2 * Double(count) + 0.35, by: 1.0 / 30) {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in MainActor.assumeIsolated { self?.publish() } }
        }
    }

    func hide() {
        glide = nil
        levelTimer?.invalidate(); levelTimer = nil
        AgentCursorFeed.shared.publish(nil)
        guard window.isVisible else { position = nil; return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.2
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.window.alphaValue < 0.01 else { return }
                self.window.orderOut(nil)
                self.position = nil
                self.link?.isPaused = true
            }
        })
    }

    private func appear(near point: CGPoint) {
        // Enter from slightly up-left so the first move still reads as motion.
        var start = CGPoint(x: point.x - 60, y: point.y - 40)
        // On the point's display: near a desk's edge the offset would otherwise land on the user's display.
        if let d = DeskDisplay.display(at: point) {
            let b = CGDisplayBounds(d)
            start = CGPoint(x: max(start.x, b.minX), y: max(start.y, b.minY))
        }
        position = start
        velocity = .zero
        poseNow = .rest
        art.setPose(.rest)
        art.setPress(1, animated: false)
        place(start)
        window.alphaValue = 0
        if let target { orderAbove(window, target: target, at: start, ours: ours) }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            window.animator().alphaValue = 1
        }
    }

    private func place(_ p: CGPoint) {
        let c = Screens.cocoa(p)
        let o = NSPoint(x: (c.x - side / 2).rounded(), y: (c.y - side / 2).rounded())
        window.setFrameOrigin(o)
        // Sub-point remainder goes to the layer so slow glides stay smooth.
        CATransaction.begin(); CATransaction.setDisableActions(true)
        art.position = CGPoint(x: c.x - o.x, y: c.y - o.y)
        CATransaction.commit()
    }

    private func publish() {
        guard let p = position else { return }
        AgentCursorFeed.shared.publish(.init(point: p, pid: pid, pose: poseNow,
                                             press: art.currentPress,
                                             config: config, trail: trail))
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let g = glide else { link.isPaused = true; return }
        let now = CACurrentMediaTime()
        let p = g.position(at: now)
        let dt = max(1.0 / 240, now - lastTick.t)
        let raw = CGVector(dx: (p.x - lastTick.p.x) / dt, dy: (p.y - lastTick.p.y) / dt)
        velocity = CGVector(dx: velocity.dx + (raw.dx - velocity.dx) * 0.45, dy: velocity.dy + (raw.dy - velocity.dy) * 0.45)
        lastTick = (now, p)
        position = p
        place(p)
        let finished = g.finished(at: now)
        if finished { glide = nil; velocity = .zero; position = g.path.p3; place(g.path.p3) }
        // Ease the pose toward its target (rotation response ~0.08 s), so turning never snaps.
        let goal = finished ? CursorPose.rest
            : CursorPose.forVelocity(velocity, rotate: config.motion.rotate, stretch: config.motion.stretch)
        poseNow = poseNow.easing(toward: goal, dt: dt)
        if finished || glide == nil, !poseNow.isRelaxed {
            glide = g.settled()   // keep ticking until the pose has relaxed
        }
        art.setPose(poseNow)
        // The trailing pointer follows a few ms behind while gliding (14 ms of travel, ≤ 4 pt) and settles
        // exactly in place when the glide ends.
        let speed = (velocity.dx * velocity.dx + velocity.dy * velocity.dy).squareRoot()
        let lag = reduceMotion || glide == nil || speed < 1 ? 0 : min(speed * 0.014, 4) / speed
        art.setTrailLag(CGVector(dx: -velocity.dx * lag, dy: -velocity.dy * lag), pose: poseNow)
        publish()
    }

    /// Re-evaluates the level while visible: the user may raise another window over the target.
    private func startLevelTimer() {
        guard levelTimer == nil else { return }
        levelTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let target = self.target, let p = self.position, self.window.isVisible else { return }
                guard let fresh = WindowInfo.entry(target.id), fresh.onScreen else { self.hide(); return }
                orderAbove(self.window, target: fresh, at: p, ours: self.ours)
            }
        }
    }
}

// MARK: - Ripple (optional click marker)

@MainActor final class Lens {
    let window = OverlayPanel(size: CGSize(width: Artwork.lensSize, height: Artwork.lensSize))
    private let layer = CALayer()
    private var frames: (key: String, images: [CGImage])?
    private var hideWork: DispatchWorkItem?

    init() {
        let root = window.contentView!.layer!
        layer.frame = root.bounds
        layer.contentsGravity = .resize
        root.addSublayer(layer)
    }

    func play(at p: CGPoint, target: WindowEntry, config: OverlayConfig, ours: Set<Int>) {
        let color: RGBA
        switch config.click.rippleColor { case .color(let c): color = c; default: color = config.accentColor }
        let scale = Screens.screen(containing: p)?.backingScaleFactor ?? 2
        let key = "\(color)\(scale)"
        if frames?.key != key { frames = (key, Artwork.lensFrames(color: color, scale: scale)) }
        let c = Screens.cocoa(p), half = Artwork.lensSize / 2
        window.setFrameOrigin(NSPoint(x: c.x - half, y: c.y - half))
        layer.contentsScale = scale
        orderAbove(window, target: target, at: p, ours: ours)
        let a = CAKeyframeAnimation(keyPath: "contents")
        a.values = frames!.images
        a.calculationMode = .discrete
        a.duration = Double(Artwork.lensFrameCount) / 60
        layer.contents = nil
        layer.add(a, forKey: "lens")
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.window.orderOut(nil) }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + a.duration, execute: work)
    }
}

// MARK: - Banner (`presence: "banner"`)

/// The slim pill: paper in Light Mode, ink in Dark Mode (`banner.appearance` pins one), hairline, the
/// mark colored by state, `<usingComputer>` and the mono `<escToCancel>`, then the lime live dot.
@MainActor final class Banner {
    let window = OverlayPanel(size: CGSize(width: 320, height: 32))
    let view = StatusPillView(frame: CGRect(x: 0, y: 0, width: 320, height: 32))
    private var hideWork: DispatchWorkItem?
    private var showing = false

    init() {
        window.level = .statusBar
        window.hasShadow = true
        window.contentView = view
    }

    func setState(_ s: AgentState) { if showing { view.setState(s) } }

    /// The pill's caption and whether it is the dark (ink) version.
    static func caption(_ config: OverlayConfig, dark: Bool) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.baseWritingDirection = config.rightToLeft ? .rightToLeft : .leftToRight
        let fg = dark ? Brand.lightFG.nsColor : Brand.ink.nsColor
        let s = NSMutableAttributedString(string: config.usingComputer,
                                          attributes: [.font: Brand.text(12, .medium), .foregroundColor: fg, .paragraphStyle: para])
        s.append(NSAttributedString(string: "  " + config.escToCancel,
                                    attributes: [.font: Brand.mono(11), .foregroundColor: (dark ? Brand.muted : Brand.soft).nsColor,
                                                 .paragraphStyle: para]))
        return s
    }

    static func isDark(_ config: OverlayConfig) -> Bool {
        switch config.banner.appearance {
        case .dark: true
        case .light: false
        case .auto: NSApp.effectiveAppearance.isDark
        }
    }

    func show(config: OverlayConfig, state: AgentState, on screen: NSScreen?) {
        hideWork?.cancel(); hideWork = nil
        layout(config: config, state: state)
        let vf = (screen ?? NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let (w, h) = (window.frame.width, window.frame.height)
        let bottom = config.banner.position == .bottom
        let frame = CGRect(x: (vf.midX - w / 2).rounded(), y: bottom ? vf.minY + 16 : vf.maxY - h - 10, width: w, height: h)
        if showing && window.isVisible {
            window.setFrame(frame, display: true, animate: false)
            window.animator().alphaValue = 1
            return
        }
        showing = true
        window.setFrame(frame.offsetBy(dx: 0, dy: bottom ? -6 : 6), display: false)
        window.alphaValue = 0
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            window.animator().alphaValue = 1
            window.animator().setFrame(frame, display: true)
        }
    }

    /// Sizes the window to the caption and draws the pill (also used offscreen by the UI demo).
    func layout(config: OverlayConfig, state: AgentState) {
        let dark = Self.isDark(config)
        let text = Self.caption(config, dark: dark)
        let h: CGFloat = 32, w = StatusPillView.rowWidth(caption: text, dotSide: 6) + 2 * 14
        window.setContentSize(CGSize(width: w, height: h))
        view.frame = CGRect(x: 0, y: 0, width: w, height: h)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let r = view.bounds.insetBy(dx: 0.25, dy: 0.25)
        view.shape.path = CGPath(roundedRect: r, cornerWidth: r.height / 2, cornerHeight: r.height / 2, transform: nil)
        view.shape.fillColor = (dark ? Brand.ink : Brand.paper).cgColor
        view.shape.strokeColor = (dark ? RGBA(r: 1, g: 1, b: 1, a: 0.12) : Brand.rule).cgColor
        view.shape.lineWidth = 0.5
        view.config = config
        view.set(caption: text, state: state, onDark: dark, band: view.bounds, dotSide: 6)
        CATransaction.commit()
    }

    /// Fades out `delay` seconds after the last session ended, unless a session restarts.
    func hide(after delay: Double) {
        guard showing, hideWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hideWork = nil
                self.showing = false
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.2
                    self.window.animator().alphaValue = 0
                }, completionHandler: {
                    MainActor.assumeIsolated { if !self.showing { self.window.orderOut(nil) } }
                })
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

extension AgentOverlay {
    /// UI demo: the banner drawn offscreen, without a session.
    @MainActor public static func demoBanner(state: AgentState, config: OverlayConfig) -> NSView {
        let b = Banner()
        b.layout(config: config, state: state)
        return b.view
    }
}

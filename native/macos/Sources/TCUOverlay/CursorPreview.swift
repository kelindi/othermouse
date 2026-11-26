import AppKit
import QuartzCore

/// The real agent cursor (`CursorLayer`, the same artwork, `Glide`, pose and press code the overlay uses)
/// for the Settings window. `demo: true` loops a short scene: glide to a stop, act (press, ripple) when the
/// cursor is close enough or `motion.maxWaitMs` ran out, pause, next stop. While gliding and acting the trailing
/// pointer shows `acting`; each pause shows the next of `restStates`, and a caption names the state, so every
/// trail color is seen. `demo: false` is a still thumbnail with the cursor centered (trail: acting).
@MainActor public final class CursorPreviewView: NSView {
    /// Stops as fractions of the bounds (y down); the Settings backdrop draws its target markers here.
    public static let stops: [CGPoint] = [CGPoint(x: 0.22, y: 0.34), CGPoint(x: 0.76, y: 0.3),
                                          CGPoint(x: 0.62, y: 0.72), CGPoint(x: 0.3, y: 0.7)]

    /// What the pauses between stops show, in turn.
    public static let restStates: [AgentState] = [.observing, .error, .paused]

    public var config = OverlayConfig() { didSet { if config != oldValue { restyle() } } }
    /// Draw the "● Reading" caption inside the preview (off when the host shows its own state key).
    public var showsCaption = true { didSet { styleCaption() } }
    /// Called on every demo state change (the Settings state key).
    public var onState: ((AgentState) -> Void)?
    /// Holds the trailing pointer at this state (a click on the Settings key); nil lets it cycle again.
    public var pinned: AgentState? { didSet { if let pinned, pinned != oldValue { show(pinned) } } }
    public let demo: Bool
    public private(set) var state = AgentState.acting
    private let art = CursorLayer()
    private let caption = CATextLayer()
    private var rest = restStates.count - 1
    private let ripple = CALayer()
    private var rippleFrames: (key: String, images: [CGImage])?
    private var link: CADisplayLink?
    private var glide: Glide?
    private var position: CGPoint?       // hotspot, y-down view points
    private var velocity = CGVector.zero
    private var pose = CursorPose.rest
    private var lastTick = 0.0
    private var stop = 0
    private var nextMove = 0.0
    private var acted = false
    private var actedAt = 0.0

    public init(demo: Bool) {
        self.demo = demo
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        ripple.bounds = CGRect(x: 0, y: 0, width: Artwork.lensSize, height: Artwork.lensSize)
        ripple.contentsGravity = .resize
        ripple.actions = ["position": NSNull(), "contents": NSNull()]
        layer?.addSublayer(ripple)
        layer?.addSublayer(art)
        caption.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull()]
        caption.fontSize = 11
        caption.alignmentMode = .left
        caption.isHidden = !demo
        layer?.addSublayer(caption)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(demo ? "Cursor preview" : "Cursor style preview")
    }
    required init?(coder: NSCoder) { nil }

    public override func viewDidMoveToWindow() {
        link?.invalidate(); link = nil
        restyle()
        guard demo, window != nil else { return }
        let l = displayLink(target: self, selector: #selector(tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l
    }

    /// Decoration only: clicks go to whatever hosts it (e.g. a style button).
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }
    public override func viewDidChangeEffectiveAppearance() { restyle() }
    public override func viewDidChangeBackingProperties() { restyle() }
    public override func layout() {
        super.layout()
        if !demo { restyle(); return }
        if position == nil, bounds.width > 0 { position = point(Self.stops[Self.stops.count - 1]) }
        if let p = position { place(p) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        caption.frame = CGRect(x: 12, y: 8, width: max(0, bounds.width - 24), height: 16)
        CATransaction.commit()
    }

    /// Demo state change: trailing pointer (crossfaded unless Reduce Motion) and caption.
    private func show(_ s: AgentState) {
        let s = pinned ?? s
        guard s != state else { return }
        state = s
        onState?(s)
        art.setTrail(config.trailPaint(s, session: "preview"), animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        styleCaption()
    }

    /// "● Reading" in the trail color (the hollow ring for paused); only for the `two` style.
    private func styleCaption() {
        guard demo else { return }
        caption.isHidden = config.cursor.style != .two || !showsCaption
        caption.contentsScale = window?.backingScaleFactor ?? 2
        // CATextLayer draws later, outside any appearance: resolve the dynamic colors now.
        var label = CGColor(gray: 0.5, alpha: 1), secondary = label
        effectiveAppearance.performAsCurrentDrawingAppearance {
            label = NSColor.labelColor.cgColor
            secondary = NSColor.secondaryLabelColor.cgColor
        }
        let (glyph, color): (String, CGColor)
        switch config.trailPaint(state, session: "preview") {
        case .solid(let c): (glyph, color) = ("● ", c.cgColor)
        case .hollow: (glyph, color) = ("○ ", label)
        }
        let font = NSFont.systemFont(ofSize: 11, weight: .medium)
        let text = NSMutableAttributedString(string: glyph, attributes: [.font: font, .foregroundColor: NSColor(cgColor: color) ?? .gray])
        text.append(NSAttributedString(string: state.title, attributes: [.font: font, .foregroundColor: NSColor(cgColor: secondary) ?? .gray]))
        caption.string = text
    }

    private func restyle() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        art.apply(config, contentsScale: window?.backingScaleFactor ?? 2, dark: dark)
        art.setTrail(config.trailPaint(state, session: "preview"), animated: false)
        styleCaption()
        guard !demo else { return }
        // Center the shape's box (not the hotspot) so every style sits in the middle of its tile.
        let k = CGFloat(config.cursor.scale)
        let box = Artwork.cursorPath(config.cursor.style).boundingBox
        place(CGPoint(x: bounds.midX - box.midX * k, y: bounds.midY - box.midY * k))
    }

    /// `p` in y-down points → the layer's position in this (y-up) view.
    private func place(_ p: CGPoint) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        art.position = CGPoint(x: p.x, y: bounds.height - p.y)
        CATransaction.commit()
    }

    private func point(_ stop: CGPoint) -> CGPoint { CGPoint(x: bounds.width * stop.x, y: bounds.height * stop.y) }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let dt = max(1.0 / 240, now - lastTick)
        lastTick = now
        guard bounds.width > 0, window?.occlusionState.contains(.visible) == true else { return }
        guard config.cursor.enabled else { art.isHidden = true; return }
        art.isHidden = false
        let here = position ?? point(Self.stops[Self.stops.count - 1])
        if position == nil || nextMove == 0 { position = here; nextMove = now + 0.4 }
        if glide == nil, now >= nextMove {
            let to = point(Self.stops[stop])
            stop = (stop + 1) % Self.stops.count
            rest = (rest + 1) % Self.restStates.count
            acted = false
            show(.acting)
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                position = to
                act(now)
            } else {
                glide = Glide(from: here, to: to, velocity: velocity, now: now, config: config.motion, bounds: bounds)
            }
        }
        if let g = glide {
            let p = g.position(at: now)
            let raw = CGVector(dx: (p.x - here.x) / dt, dy: (p.y - here.y) / dt)
            velocity = CGVector(dx: velocity.dx + (raw.dx - velocity.dx) * 0.45, dy: velocity.dy + (raw.dy - velocity.dy) * 0.45)
            position = p
            if !acted, g.arrived(at: now) || now - g.start >= config.motion.maxWaitMs / 1000 { act(now) }
            if g.finished(at: now) { glide = nil; velocity = .zero; position = g.path.p3 }
        }
        if acted, state == .acting, now - actedAt >= AgentStateMachine.actingHold { show(Self.restStates[rest]) }
        let goal = glide == nil ? CursorPose.rest
            : CursorPose.forVelocity(velocity, rotate: config.motion.rotate, stretch: config.motion.stretch)
        pose = pose.easing(toward: goal, dt: dt)
        art.setPose(pose)
        place(position!)
    }

    /// What the overlay does at the action point: press and the optional ripple, then a pause.
    private func act(_ now: Double) {
        acted = true
        actedAt = now
        nextMove = now + 1.5  // long enough to read the rest state after the acting hold
        guard let p = position else { return }
        if config.click.press { art.press(count: 1, scale: CGFloat(config.click.pressScale)) }
        guard config.click.ripple else { return }
        let color: RGBA
        switch config.click.rippleColor { case .color(let c): color = c; default: color = config.accentColor }
        let scale = window?.backingScaleFactor ?? 2
        let key = "\(color)\(scale)"
        if rippleFrames?.key != key { rippleFrames = (key, Artwork.lensFrames(color: color, scale: scale)) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        ripple.position = CGPoint(x: p.x, y: bounds.height - p.y)
        ripple.contentsScale = scale
        ripple.contents = nil
        CATransaction.commit()
        let a = CAKeyframeAnimation(keyPath: "contents")
        a.values = rippleFrames!.images
        a.calculationMode = .discrete
        a.duration = Double(Artwork.lensFrameCount) / 60
        ripple.add(a, forKey: "lens")
    }
}

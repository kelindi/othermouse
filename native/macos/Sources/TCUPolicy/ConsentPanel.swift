import AppKit
import TCUOverlay
import TCUProtocol

/// The native card for the service's own yes/no confirmations (`Consent`: starting Computer History, the History
/// summarizer, the forbidden-target override). A compact paper card with a red hairline: a title in the display serif,
/// who is asking, the question, a line of detail, then the allow button and `Don't allow` (Esc). Deny by default: there
/// is no Return key, so it needs a click; Esc or the deadline mean no. Where it appears follows `overlay.presence`.
///
/// It never takes key focus from the user's app by itself: it is non-activating and becomes key only when clicked, so
/// typing that was meant for another app cannot answer it. Keys and clicks in its first 600 ms are ignored.
@MainActor
final class ConsentPanel: NSObject {
    private static var open: Set<ConsentPanel> = []
    /// True while a card is key: the Esc tap then leaves that Esc to the card ("Don't allow") instead of stopping.
    nonisolated(unsafe) static var isPresenting = false
    static let inputDelay: TimeInterval = 0.6

    let panel: NSPanel
    let surfaces: Surfaces
    private var continuation: CheckedContinuation<Bool, Never>?

    /// Shows the card and waits for a click; `deadline` (the request deadline) resolves to no.
    static func confirm(title: String, question: String, detail: String?, requester: String? = nil,
                        allow: String = "Allow", deadline: Date?) async -> Bool {
        let prompt = ConsentPanel(title: title, question: question, detail: detail, requester: requester, allow: allow)
        if let deadline {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                prompt.finish(false)
            }
        }
        return await withCheckedContinuation { continuation in
            prompt.continuation = continuation
            prompt.present()
        }
    }

    /// Esc stopped the agents: every open card answers `Don't allow`.
    static func denyAll() { for p in open { p.finish(false) } }

    init(title: String, question: String, detail: String?, requester: String? = nil,
         allow: String = "Allow", surfaces: Surfaces = OverlayConfig.current().surfaces) {
        self.surfaces = surfaces
        let ink = surfaces.consentInk
        let card = CardPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 140),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel = card
        super.init()
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.animationBehavior = .none
        panel.title = question

        let baseWidth: CGFloat = ink ? 460 : 404, pad: CGFloat = ink ? 22 : 16
        let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
        let side: CGFloat = ink ? 28 : 20
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: side), icon.heightAnchor.constraint(equalToConstant: side)])
        icon.setAccessibilityElement(false)
        let fg = ink ? Brand.lightFG.nsColor : Brand.inkColor
        let name = NSTextField(labelWithAttributedString: Brand.displayString(title, size: ink ? 34 : 19, color: fg))
        name.lineBreakMode = .byTruncatingTail
        name.setAccessibilityElement(false)  // the question below says it
        let head = NSStackView(views: [icon, name])
        head.spacing = ink ? 10 : 8
        head.alignment = .centerY

        let deny = PillButton(title: "Don't allow", hint: nil, kind: .plain, target: self, action: #selector(denyClicked))
        deny.keyEquivalent = "\u{1b}"
        let yes = PillButton(title: allow, hint: nil, kind: .primary, target: self, action: #selector(allowClicked))
        let footer = NSStackView(views: [yes, NSView(), deny])
        footer.spacing = 6
        let footerWidth = yes.intrinsicContentSize.width + deny.intrinsicContentSize.width + 12
        let width = max(baseWidth, footerWidth + 2 * pad + 12)

        var text: [NSView] = [head]
        if let requester {
            let who = NSTextField(wrappingLabelWithString: requester)
            who.font = Brand.text(ink ? 13 : 12, .medium)
            who.textColor = ink ? Brand.lightFG.nsColor : Brand.inkColor
            who.preferredMaxLayoutWidth = width - 2 * pad
            text.append(who)
        }
        let ask = NSTextField(wrappingLabelWithString: question)
        ask.font = Brand.text(ink ? 14 : 12.5)
        ask.textColor = ink ? Brand.lightFG.nsColor.withAlphaComponent(0.9) : Brand.inkColor
        ask.preferredMaxLayoutWidth = width - 2 * pad
        text.append(ask)
        if let detail {
            let label = NSTextField(wrappingLabelWithString: detail)
            label.font = Brand.text(ink ? 12.5 : 11.5)
            label.textColor = ink ? Brand.muted.nsColor : Brand.softColor
            label.preferredMaxLayoutWidth = width - 2 * pad
            text.append(label)
        }

        let stack = NSStackView(views: text + [footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = ink ? 8 : 6
        stack.setCustomSpacing(ink ? 20 : 14, after: text.last!)
        stack.edgeInsets = NSEdgeInsets(top: pad, left: pad, bottom: pad - 2, right: pad)
        footer.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * pad).isActive = true
        stack.widthAnchor.constraint(equalToConstant: width).isActive = true
        let view = CardView(ink: ink, alert: true, radius: ink ? 14 : 12)
        if ink { view.appearance = NSAppearance(named: .darkAqua) }  // paper buttons on the black card
        view.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor), stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.topAnchor), stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        panel.contentView = view
        panel.setContentSize(stack.fittingSize)
        panel.setAccessibilityLabel(question)
    }

    func present() {
        Self.open.insert(self)
        (panel as? CardPanel)?.shownAt = Date()
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        let target = screen.map(ScreenGeometry.init).map {
            PresenceLayout.cardFrame($0, size: panel.frame.size, placement: surfaces.consent,
                                     anchorX: StatusItemController.shared.anchorX(on: $0))
        } ?? panel.frame
        // Ordered front without becoming key: the user's app keeps focus until they click the card.
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if surfaces.consentInk || reduce {  // loud: a hard cut, like the title cards
            panel.setFrame(target, display: true)
            panel.orderFrontRegardless()
            return
        }
        // Drops 6 pt from the status item while fading in.
        let drops = surfaces.consent == .statusItem
        panel.setFrame(target.offsetBy(dx: 0, dy: drops ? 6 : 0), display: true)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(target, display: true)
        }
    }

    @objc private func denyClicked() { finish(false) }
    @objc private func allowClicked() { finish(true) }

    func finish(_ allowed: Bool) {
        guard Self.open.contains(self) else { return }
        panel.close()
        Self.open.remove(self)
        // Clear on the next turn of the run loop so the Esc keyDown that closed us is still swallowed.
        DispatchQueue.main.async { Self.isPresenting = Self.open.contains { $0.panel.isKeyWindow } }
        continuation?.resume(returning: allowed)
        continuation = nil
    }
}

/// Borderless non-activating panel that becomes key only once the user clicks it (then Return / Esc reach its
/// buttons), and drops keys and clicks during its first `ConsentPanel.inputDelay`.
final class CardPanel: NSPanel {
    var shownAt = Date.distantFuture
    private var clicked = false
    override var canBecomeKey: Bool { clicked }

    /// Input arriving before the card has been on screen long enough to be read is dropped.
    static func acceptsInput(shownAt: Date, now: Date = Date()) -> Bool {
        now.timeIntervalSince(shownAt) >= ConsentPanel.inputDelay
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown:
            guard Self.acceptsInput(shownAt: shownAt) else { return }
            if event.type != .keyDown && event.type != .keyUp && !clicked {
                clicked = true
                makeKey()
            }
        default: break
        }
        super.sendEvent(event)
    }

    override func becomeKey() {
        super.becomeKey()
        ConsentPanel.isPresenting = true
    }

    override func resignKey() {
        super.resignKey()
        ConsentPanel.isPresenting = false
    }
}

/// The card surface: paper with a hairline (red for confirmations), or ink for the loud version.
public final class CardView: NSView {
    let ink: Bool, alert: Bool, radius: CGFloat
    public init(ink: Bool, alert: Bool, radius: CGFloat) {
        self.ink = ink; self.alert = alert; self.radius = radius
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }
    public override var mouseDownCanMoveWindow: Bool { true }
    public override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let shape = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
        (ink ? Brand.ink.nsColor : Brand.paperColor).setFill()
        shape.fill()
        (alert ? Brand.red.nsColor : ink ? NSColor(white: 1, alpha: 0.14) : Brand.ruleColor).setStroke()
        shape.lineWidth = alert ? 1 : 0.5
        shape.stroke()
    }
}

/// Quiet capsule button: 26 pt tall, 12 pt medium label, optional dimmer key hint. `primary` is filled with ink
/// (paper on dark surfaces), `outline` has a hairline, `plain` is text only.
public final class PillButton: NSButton {
    public enum Kind { case primary, outline, plain }
    let kind: Kind
    let hint: String?

    public init(title: String, hint: String?, kind: Kind, target: AnyObject?, action: Selector?) {
        self.kind = kind
        self.hint = hint
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        setButtonType(.momentaryChange)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { nil }

    /// A click on a card that is not key yet still presses the button (the card becomes key on that click).
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var dark: Bool { effectiveAppearance.isDark }
    private var foreground: NSColor {
        switch kind {
        case .primary: dark ? Brand.ink.nsColor : Brand.paper.nsColor
        case .outline: dark ? Brand.lightFG.nsColor : Brand.ink.nsColor
        case .plain: dark ? Brand.muted.nsColor : Brand.soft.nsColor
        }
    }

    private var label: NSAttributedString {
        let s = NSMutableAttributedString(string: title, attributes: [.font: Brand.text(12, .medium), .foregroundColor: foreground])
        if let hint {
            s.append(NSAttributedString(string: "  " + hint, attributes: [.font: Brand.mono(10.5),
                                                                            .foregroundColor: foreground.withAlphaComponent(0.5)]))
        }
        return s
    }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(label.size().width) + (kind == .plain ? 12 : 22), height: 26)
    }

    public override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12.5, yRadius: 12.5)
        switch kind {
        case .primary:
            (dark ? Brand.paper : Brand.ink).nsColor.withAlphaComponent(isHighlighted ? 0.75 : 1).setFill()
            shape.fill()
        case .outline:
            (dark ? NSColor(white: 1, alpha: isHighlighted ? 0.12 : 0) : NSColor(white: 0, alpha: isHighlighted ? 0.05 : 0)).setFill()
            shape.fill()
            (dark ? NSColor(white: 1, alpha: 0.18) : Brand.rule.nsColor).setStroke()
            shape.lineWidth = 1
            shape.stroke()
        case .plain:
            if isHighlighted { NSColor(white: dark ? 1 : 0, alpha: 0.06).setFill(); shape.fill() }
        }
        let text = label, size = text.size()
        text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }
}

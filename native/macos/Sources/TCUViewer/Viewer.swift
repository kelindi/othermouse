import AppKit
import CoreMedia
import TCUActions
import TCUDesk
import TCUOverlay
import TCUProtocol
import QuartzCore
@preconcurrency import ScreenCaptureKit

/// Turn-scoped visibility rule of the PiP viewer. Pure, so it is unit-tested.
public struct ViewerPolicy: Sendable, Equatable {
    public var forced: TCUViewerRequest.Mode?   // show/hide for this turn; nil = config default
    public var configMode = OverlayConfig.ViewerMode.auto  // `overlay.viewer.mode` (legacy `viewer: "off"`)
    public var closedForTurn = false            // the user clicked the close button

    public init() {}

    /// `appVisibleToUser`: the controlled app is frontmost and its window is on the active Space and
    /// on the display the user is on.
    public func shouldShow(hasSession: Bool, appVisibleToUser: Bool, canCapture: Bool) -> Bool {
        guard hasSession, canCapture, !closedForTurn else { return false }
        let mode: TCUViewerRequest.Mode = switch configMode { case .auto: .auto; case .always: .show; case .never: .hide }
        switch forced ?? mode {
        case .show: return true
        case .hide: return false
        case .auto: return !appVisibleToUser
        }
    }

    public mutating func endTurn() { forced = nil; closedForTurn = false }
}

/// Floating live view of the controlled window. An app on a desk (TCUDesk) is shown from its desk, and the viewer gets
/// the desk controls: bring the app here / send it back, and "click to control" (the user's input forwarded into it).
public final class ViewerController: AgentActivityObserver, @unchecked Sendable {
    public static let shared = ViewerController()

    @MainActor private var policy = ViewerPolicy()
    @MainActor private var current: AppRef?
    @MainActor private(set) var panel: ViewerPanel?
    @MainActor private var stream: WindowStream?
    @MainActor private var deskStream: DeskStream?
    @MainActor private var observing = false
    /// While a desk is on view: windows opening, closing or moving there are picked up without an agent event.
    @MainActor private var deskTimer: Timer?
    @MainActor private var desk: DeskPlacement?
    @MainActor private let keys = KeyCapture()
    @MainActor var keysCaptured: Bool { keys.isInstalled }
    @MainActor private var focus: UserInput.Focus?
    @MainActor private var focusTask: Task<Void, Never>?
    /// The window a forwarded press went to: its drag and release follow it there.
    @MainActor private var pressTarget: DeskViewMapping.Hit?

    public init() {}

    @MainActor public func handle(_ event: AgentActivityEvent) async {
        switch event {
        case .sessionStarted(let app), .observed(let app), .willAct(let app, _, _, _), .didAct(let app, _, _):
            if current?.pid != app.pid || app.windowID != nil { current = app }
            evaluate()
        case .sessionEnded(let app):
            if current?.pid == app.pid { current = nil; evaluate() }
        case .stoppedByUser, .turnEnded:
            current = nil
            policy.endTurn()
            evaluate()
        case .actionFailed:
            break
        }
    }

    /// `TCUViewerRequest`: force show/hide (or back to auto) for the rest of the turn.
    @MainActor public func request(mode: TCUViewerRequest.Mode, app: AppRef?) {
        policy.forced = mode
        if mode == .show { policy.closedForTurn = false }
        if let app { current = app }
        evaluate()
    }

    /// Settings changed mode, size, corner or cursor: re-evaluate now if a session is live.
    @MainActor func configChanged() { if current != nil { evaluate() } }

    @MainActor func evaluate() {
        startObservingWorkspace()
        let config = OverlayConfig.current()
        policy.configMode = config.viewer.mode
        var window = current.flatMap { app in
            app.windowID.flatMap { Windows.entry($0) } ?? Windows.mainWindow(of: app.pid)
        }
        // On its desk: the agent's windows there, one tight or several together (DeskViewContent).
        let placement = current.flatMap { DeskPlacement.of($0.pid) }
        var content: DeskViewContent?
        if let placement, !placement.here, let app = current {
            let mine = Windows.list(.optionOnScreenOnly).filter { placement.pids.contains($0.pid) && placement.bounds.intersects($0.bounds) }
            let ordered = mine.filter { $0.id == window?.id } + mine.filter { $0.id != window?.id }
            content = DeskViewContent.choose(focus: window?.id, windows: ordered.map { .init(id: $0.id, bounds: $0.bounds) },
                                             desk: placement.bounds)
            switch content {
            case .window(let id, _)?: window = mine.first { $0.id == id } ?? window
            case .desk(let r)?: window = Windows.Entry(id: window?.id ?? 0, pid: app.pid, bounds: r, onScreen: true)
            case nil: break
            }
        }
        desk = content == nil ? nil : placement
        let show = policy.shouldShow(hasSession: current != nil && window != nil,
                                     appVisibleToUser: content == nil && (window.map { visibleToUser($0) } ?? false),
                                     canCapture: CGPreflightScreenCaptureAccess())
        guard show, let app = current, let window else { hide(); return }
        let panel = self.panel ?? ViewerPanel { [weak self] in
            MainActor.assumeIsolated {
                self?.policy.closedForTurn = true
                self?.hide()
            }
        }
        // The user dragged it to a new size: capture at that size (the old stream would be upscaled).
        panel.onResized = { [weak self] in
            self?.stream?.stop(); self?.stream = nil
            self?.deskStream?.stop(); self?.deskStream = nil
            self?.evaluate()
        }
        panel.onMove = { [weak self] in self?.moveCurrent() }
        panel.onControl = { [weak self] on in self?.setControlling(on) }
        panel.onInput = { [weak self] event, point in self?.forward(event, at: point) }
        self.panel = panel
        let name = NSRunningApplication(processIdentifier: app.pid)?.localizedName ?? app.bundleIdentifier
        panel.present(title: name, icon: NSRunningApplication(processIdentifier: app.pid)?.icon,
                      window: window, config: config,
                      desk: chrome(placement, content, name: name))
        if let content, let placement {
            stream?.stop(); stream = nil
            let crop = content.source.offsetBy(dx: -placement.bounds.minX, dy: -placement.bounds.minY)
            if let s = deskStream, s.displayID == placement.displayID, s.pids == placement.pids {
                s.update(crop: crop, size: panel.videoPixelSize)
            } else {
                deskStream?.stop()
                deskStream = DeskStream(displayID: placement.displayID, pids: placement.pids, crop: crop,
                                        size: panel.videoPixelSize) { [weak panel] surface in panel?.show(frame: surface) }
            }
            if deskTimer == nil {
                deskTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { if self?.current != nil, self?.desk != nil { self?.evaluate() } }
                }
            }
        } else {
            deskStream?.stop(); deskStream = nil
            deskTimer?.invalidate(); deskTimer = nil
            if stream?.windowID != window.id {
                stream?.stop()
                stream = WindowStream(windowID: window.id, size: panel.videoPixelSize) { [weak panel] surface in
                    panel?.show(frame: surface)
                }
            }
        }
    }

    /// The strip's desk controls: for an app on its desk (shown from there) or brought here; none otherwise.
    @MainActor private func chrome(_ p: DeskPlacement?, _ content: DeskViewContent?, name: String) -> ViewerPanel.DeskChrome? {
        guard let p, p.here || content != nil else { return nil }
        let whole = if case .desk? = content { true } else { false }
        return ViewerPanel.DeskChrome(app: name, here: p.here, whole: whole)
    }

    @MainActor private func hide() {
        panel?.releaseControl()
        stream?.stop(); stream = nil
        deskStream?.stop(); deskStream = nil
        deskTimer?.invalidate(); deskTimer = nil
        desk = nil
        panel?.dismiss()
    }

    // MARK: Desk controls

    /// The strip's move button: bring the app here, or send it back to its desk.
    @MainActor private func moveCurrent() {
        guard let pid = current?.pid, let placement = DeskPlacement.of(pid) else { return }
        panel?.releaseControl()
        if placement.here { Task { await DeskManager.shared.sendBack(pid: pid); self.evaluate() } } else {
            DeskManager.shared.bringHere(pid: pid)
            evaluate()
        }
    }

    /// The user took or released control (DeskControl): agents' actions on the app wait meanwhile (UserControl, the
    /// gate), keys go to the app instead of the user's front app (KeyCapture), and the app believes it is active.
    @MainActor private func setControlling(_ on: Bool) {
        focusTask?.cancel(); focusTask = nil
        focus?.end(); focus = nil
        pressTarget = nil
        hitCache = nil
        guard on, let app = current, let panel else {
            UserControl.shared.end()
            keys.stop()
            return
        }
        UserControl.shared.begin(pid: app.pid)
        keys.start(target: app.pid) { [weak self] in self?.panel?.releaseControl() }
        let window = UserInput.Window(pid: app.pid, windowID: panel.windowID, frame: panel.windowBounds)
        guard window.windowID != 0 else { return }
        focusTask = Task { @MainActor [weak self] in
            let f = await UserInput.focus(window)
            if Task.isCancelled || self?.panel?.isControlling != true { f.end() } else { self?.focus = f }
        }
    }

    /// A pointer event over the video while controlling, at the global point it shows: to the desk window under it.
    @MainActor private func forward(_ e: NSEvent, at p: CGPoint) {
        guard let desk else { return }
        // A press reads the window list fresh; moves and scrolls (60-120 a second) share one read per 0.1 s.
        func hit(fresh: Bool = false) -> DeskViewMapping.Hit? {
            DeskViewMapping.target(at: p, windows: hits(fresh: fresh), pids: desk.pids)
        }
        let target: DeskViewMapping.Hit?
        switch e.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            pressTarget = hit(fresh: true)
            target = pressTarget
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            target = pressTarget ?? hit()
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            target = pressTarget ?? hit()
            pressTarget = nil
        default:
            target = hit()
        }
        guard let target else { return }
        keys.target = target.pid
        let window = UserInput.Window(pid: target.pid, windowID: target.id, frame: target.bounds)
        if e.type == .scrollWheel {
            if let cg = e.cgEvent { UserInput.scroll(cg, at: p, window: window) }
            return
        }
        let clicks: Int = switch e.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp: e.clickCount
        case .mouseMoved: 0
        default: 1
        }
        UserInput.mouse(e.type, at: p, window: window, button: e.buttonNumber, clickCount: clicks,
                        flags: CGEventFlags(rawValue: UInt64(e.modifierFlags.rawValue)),
                        eventNumber: e.type == .mouseMoved ? 0 : e.eventNumber)
    }

    @MainActor private var hitCache: (at: TimeInterval, hits: [DeskViewMapping.Hit])?
    @MainActor private func hits(fresh: Bool) -> [DeskViewMapping.Hit] {
        let now = ProcessInfo.processInfo.systemUptime
        if !fresh, let c = hitCache, now - c.at < 0.1 { return c.hits }
        let h = Windows.hits()
        hitCache = (now, h)
        return h
    }

    @MainActor private func visibleToUser(_ w: Windows.Entry) -> Bool {
        guard w.onScreen, NSWorkspace.shared.frontmostApplication?.processIdentifier == w.pid else { return false }
        let mouse = NSEvent.mouseLocation
        let userScreen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let center = NSPoint(x: w.bounds.midX, y: primaryH - w.bounds.midY)
        return userScreen.map { NSMouseInRect(center, $0.frame, false) } ?? true
    }

    @MainActor private func startObservingWorkspace() {
        guard !observing else { return }
        observing = true
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if self?.current != nil { self?.evaluate() } }
            }
        }
    }
}

/// An app's desk (TCUDesk), as the viewer needs it.
struct DeskPlacement: Equatable {
    var displayID: CGDirectDisplayID
    /// Global top-left points.
    var bounds: CGRect
    /// The apps whose windows are on that desk now (not brought here).
    var pids: Set<Int32>
    /// This app was brought to the user's display.
    var here: Bool

    @MainActor static func of(_ pid: Int32) -> DeskPlacement? {
        guard !DeskManager.shared.isEmpty else { return nil }  // no desk: nothing to read (status() loads the config)
        for d in DeskManager.shared.status().desks {
            guard let app = d.apps.first(where: { $0.pid == pid }) else { continue }
            return DeskPlacement(displayID: d.displayID, bounds: d.bounds,
                                 pids: Set(d.apps.filter { !$0.here }.map(\.pid)), here: app.here)
        }
        return nil
    }
}

enum Windows {
    struct Entry { var id: CGWindowID, pid: Int32, bounds: CGRect, onScreen: Bool }

    static func list(_ options: CGWindowListOption, _ relativeTo: CGWindowID = kCGNullWindowID) -> [Entry] {
        (CGWindowListCopyWindowInfo(options, relativeTo) as? [[String: Any]] ?? []).compactMap { d in
            guard let id = d[kCGWindowNumber as String] as? CGWindowID, let pid = d[kCGWindowOwnerPID as String] as? Int32,
                  (d[kCGWindowLayer as String] as? Int ?? 0) == 0,
                  let b = d[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: b),
                  bounds.width > 40, bounds.height > 40 else { return nil }
            return Entry(id: id, pid: pid, bounds: bounds, onScreen: d[kCGWindowIsOnscreen as String] as? Bool ?? false)
        }
    }

    static func entry(_ id: CGWindowID) -> Entry? { list(.optionIncludingWindow, id).first }

    /// Every on-screen window, front to back, with its layer (menus and popovers included): where a forwarded click lands.
    static func hits() -> [DeskViewMapping.Hit] {
        (CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []).compactMap { d in
            guard let id = d[kCGWindowNumber as String] as? CGWindowID, let pid = d[kCGWindowOwnerPID as String] as? Int32,
                  let b = d[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: b)
            else { return nil }
            return DeskViewMapping.Hit(id: id, pid: pid, layer: d[kCGWindowLayer as String] as? Int ?? 0, bounds: bounds)
        }
    }

    /// Frontmost normal window of `pid`, on-screen first (CGWindowList is front-to-back).
    static func mainWindow(of pid: Int32) -> Entry? {
        let mine = list(.optionAll).filter { $0.pid == pid }
        return mine.first(where: \.onScreen) ?? mine.first
    }
}

// MARK: - Panel

/// Non-activating floating PiP: the live video alone, aspect-fit
/// into a square of side `viewer.size` (default 320, ≤ 1000), corner radius 8 (continuous), a hairline and
/// a soft layer shadow. On hover the frame darkens 6 % and a fogged top strip fades in (0.15 s) with the app name (mono),
/// for a desk app the move button ("Bring here" / "Send back", `pip.exit` / `pip.enter`), and the close button.
/// It springs in from scale 0.72 with an 18 pt blur and out the same way in 0.22 s (a plain fade with Reduce Motion).
/// `menubar` presence (glance): it rests as a ~120 pt chip in its corner with a "<app> · live" tag, expands to
/// the full size on hover (0.2 s ease-out) and collapses 0.6 s after the pointer leaves.
/// The agent cursor is drawn into the video where it is in the target window.
/// Dragging any corner of the expanded video resizes it (the opposite corner stays put); the size is saved to
/// `overlay.viewer.size`.
/// A desk app gets a footer under the video ("Click to use it yourself"): a click on the video or the footer takes
/// control (a violet ring with a soft glow, the footer violet with "You’re in control · Esc to hand back" for as long as
/// it lasts) and from then on the user's clicks, drags, scrolls and keys go to the app. Esc, the footer, or the pointer
/// leaving gives it back. The strip stays the panel's: it is never forwarded.
@MainActor final class ViewerPanel: NSObject {
    static let radius: CGFloat = 8, pad: CGFloat = 24, strip: CGFloat = StripLayout.height, chipSide: CGFloat = 120
    /// A desk app's chrome: `here` once brought to the user's display; `whole` when the video shows several of the
    /// agent's windows together.
    struct DeskChrome: Equatable { var app: String; var here: Bool; var whole = false }

    private let panel: NSPanel
    private let card = CALayer()        // shadow + rounded clip host
    private let clip = CALayer()
    private let video = CALayer()
    private let hoverDim = CALayer()
    private let fog = CAGradientLayer()
    private let cursor = CursorLayer()
    private let tag = CALayer(), tagText = CATextLayer()
    private var tagTitle = ""
    private let ring = CALayer()        // controlling: a focus ring just inside the card's edge
    private let title = StripTitle()
    private var size: CGFloat = 320
    /// The user is dragging a corner: the config's size is ignored until they let go.
    private var resizing = false
    var onResized: (() -> Void)?
    /// The move button: bring the desk app here, or send it back.
    var onMove: (() -> Void)?
    /// Control taken (true) or given back (false).
    var onControl: ((Bool) -> Void)?
    /// A pointer event to forward while controlling, with the global point it lands on.
    var onInput: ((NSEvent, CGPoint) -> Void)?
    private var grips: [ResizeGrip] = []
    private var aspect: CGFloat = 0
    private var corner = OverlayConfig.Corner.bottomRight
    private var placed = false
    private var visible = false
    /// Glance mode (`menubar` presence): collapsed unless hovered.
    private(set) var chip = false
    private(set) var expanded = true
    private var hovered = false
    private var collapseWork: DispatchWorkItem?
    private(set) var windowBounds: CGRect = .zero   // what the video shows, global top-left points
    private(set) var windowID: CGWindowID = 0
    private(set) var pid: Int32 = 0
    private(set) var desk: DeskChrome?
    private var control = DeskControl()
    /// Offscreen snapshots set hover themselves; live, it also follows where the pointer really is.
    var tracksPointer = true
    /// Offscreen snapshots: never ordered on screen.
    var offscreen = false
    private var contentView: HoverView!, close: StripButton!, move: StripButton!, input: VideoInputView!, footer: DeskFooter!

    var isControlling: Bool { control.isControlling }
    /// The app can be stepped into now (on its desk, viewer shown and expanded).
    var canControl: Bool { control.available }
    /// The footer under the video: whenever the app is on its desk (expanded or not, so the panel's size never changes
    /// with hover).
    private var showsFooter: Bool { desk.map { !$0.here } ?? false }
    var isVisible: Bool { visible }
    /// The live desk check drives the real input path: the input view, and where the video sits in the panel's window.
    var probe: (input: VideoInputView, videoBox: CGRect, card: CGRect, windowNumber: Int) {
        (input, video.bounds, card.frame, panel.windowNumber)
    }
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init(onClose: @escaping @Sendable () -> Void) {
        panel = KeylessPanel(contentRect: CGRect(x: 0, y: 0, width: 248, height: 200),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.appearance = NSAppearance(named: .darkAqua)  // white controls over the fog
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false                            // the shadow is a layer
        panel.level = .floating
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]

        let root = HoverView()
        root.wantsLayer = true
        root.layerUsesCoreImageFilters = true
        root.autoresizingMask = [.width, .height]
        root.onHover = { [weak self] in self?.setHovered($0) }
        panel.contentView = root
        contentView = root

        card.shadowColor = CGColor(gray: 0, alpha: 1)
        card.shadowOpacity = 0.14
        card.shadowOffset = CGSize(width: 0, height: -4)
        card.shadowRadius = 10
        root.layer!.addSublayer(card)

        video.contentsGravity = .resizeAspect
        video.backgroundColor = Self.videoBackground(desk: false)
        video.masksToBounds = true
        // The rounded clip holds the video and (desk apps) the footer, with one hairline around both.
        clip.cornerRadius = Self.radius
        clip.cornerCurve = .continuous
        clip.masksToBounds = true
        clip.borderWidth = 0.5
        clip.borderColor = CGColor(gray: 0, alpha: 0.18)  // hairline
        card.addSublayer(clip)
        clip.addSublayer(video)
        video.addSublayer(cursor)
        cursor.isHidden = true

        hoverDim.backgroundColor = CGColor(gray: 0, alpha: 0.06)
        hoverDim.opacity = 0
        video.addSublayer(hoverDim)
        // Darkest at the top edge (behind the title and buttons), easing out to clear with no hard edge.
        // Layer space is y-up, so the gradient runs from y = 1 (top) to y = 0.
        fog.startPoint = CGPoint(x: 0.5, y: 1)
        fog.endPoint = CGPoint(x: 0.5, y: 0)
        fog.colors = [0.4, 0.3, 0.16, 0.06, 0].map { CGColor(gray: 0, alpha: $0) }
        fog.locations = [0, 0.35, 0.6, 0.8, 1]
        fog.opacity = 0
        video.addSublayer(fog)

        // The chip's "<app> · live" tag: mono on a small ink plate, bottom-left.
        tag.backgroundColor = CGColor(gray: 0.04, alpha: 0.64)
        tag.cornerRadius = 4
        tag.opacity = 0
        tagText.contentsScale = 2
        tag.addSublayer(tagText)
        video.addSublayer(tag)

        ring.cornerRadius = Self.radius
        ring.cornerCurve = .continuous
        ring.borderWidth = 2.5
        ring.shadowColor = Self.ringColor  // a soft violet glow outside the card: you have the mouse
        ring.shadowOpacity = 0.55
        ring.shadowRadius = 7
        ring.shadowOffset = .zero
        ring.borderColor = Self.ringColor
        ring.opacity = 0
        card.addSublayer(ring)

        let input = VideoInputView()
        input.panel = self
        root.addSubview(input)
        self.input = input

        let footer = DeskFooter()
        footer.isHidden = true
        footer.onPress = { [weak self] in
            guard let self else { return }
            if self.control.isControlling { self.releaseControl() } else { self.videoClicked() }
        }
        root.addSubview(footer)
        self.footer = footer
        clip.insertSublayer(footer.content, below: video)

        title.alphaValue = 0
        root.addSubview(title)

        let move = StripButton(symbol: "pip.exit", label: DeskText.bringHereShort, help: "")
        move.onPress = { [weak self] in self?.onMove?() }
        move.alphaValue = 0
        move.isHidden = true
        root.addSubview(move)
        self.move = move

        let close = StripButton(symbol: "xmark", label: nil, help: "Hide until the next turn")
        close.onPress = onClose
        close.alphaValue = 0
        root.addSubview(close)
        self.close = close

        for g in ResizeGrip.Corner.allCases {
            let grip = ResizeGrip(g)
            grip.onDrag = { [weak self] phase in self?.resize(from: g, phase) }
            root.addSubview(grip)
            grips.append(grip)
        }

        AgentCursorFeed.shared.observe { [weak self] state in self?.showCursor(state) }
    }

    /// Behind the video until the first frame, and behind a desk's windows (the gaps between several): the brand well
    /// in the user's appearance for a desk, the old graphite for a single window.
    static func videoBackground(desk: Bool) -> CGColor {
        guard desk else { return NSColor(white: 0.12, alpha: 1).cgColor }
        return (NSApp?.effectiveAppearance.isDark ?? false) ? RGBA(hex: "#222222")!.cgColor : RGBA(hex: "#f6f6f4")!.cgColor
    }

    /// The controlling ring: the brand's focus violet, lifted in Dark Mode so it holds against dark windows.
    static var ringColor: CGColor {
        Brand.violet.legible(on: (NSApp?.effectiveAppearance.isDark ?? false) ? .darkBar : .lightBar).cgColor
    }

    /// The largest side that still fits the screen the panel is on.
    private var maxSide: CGFloat {
        let vf = (panel.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let a = max(aspect, 0.01)
        let fit = a <= 1 ? min(vf.width, vf.height / a) : min(vf.height, vf.width * a)
        return max(120, min(CGFloat(OverlayConfig.Viewer.sizeRange.upperBound), fit - 32))
    }

    private var resizeAnchor = CGPoint.zero   // the card corner that stays put, in screen points

    /// A corner drag: the card follows the pointer, keeping its aspect and its opposite corner.
    private func resize(from g: ResizeGrip.Corner, _ phase: ResizeGrip.Phase) {
        let cardOnScreen = { [panel, card] in panel.convertToScreen(card.frame) }
        switch phase {
        case .began:
            let c = cardOnScreen()
            resizeAnchor = CGPoint(x: g.left ? c.maxX : c.minX, y: g.top ? c.minY : c.maxY)
            resizing = true
        case .moved:
            let p = NSEvent.mouseLocation, a = max(aspect, 0.01)
            let dx = abs(p.x - resizeAnchor.x), dy = abs(p.y - resizeAnchor.y)
            let wanted = a <= 1 ? max(dx, dy / a) : max(dy, dx * a)
            let s = max(CGFloat(OverlayConfig.Viewer.sizeRange.lowerBound), min(maxSide, wanted.rounded()))
            guard s != size else { return }
            size = s
            layout()
            // Put the opposite corner back where it was.
            let c = cardOnScreen()
            let now = CGPoint(x: g.left ? c.maxX : c.minX, y: g.top ? c.minY : c.maxY)
            var o = panel.frame.origin
            o.x += resizeAnchor.x - now.x; o.y += resizeAnchor.y - now.y
            panel.setFrameOrigin(o)
        case .ended:
            resizing = false
            let url = OverlayConfig.defaultURL
            if var root = try? ConfigFile.read(url) {
                ConfigFile.set(&root, ["overlay", "viewer", "size"], Double(size))
                try? ConfigFile.write(root, to: url)
            }
            onResized?()
            if !panel.convertToScreen(card.frame).contains(NSEvent.mouseLocation) { setHovered(false) }
        }
    }

    /// Pixel size to request from the stream: the expanded video at the display's backing scale (so hovering a chip
    /// never shows a blurry frame).
    var videoPixelSize: CGSize {
        let s = panel.screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let v = Self.displaySize(aspect: max(aspect, 0.01), size: size)
        return CGSize(width: max(2, v.width * s), height: max(2, v.height * s))
    }

    func present(title text: String, icon image: NSImage?, window: Windows.Entry, config: OverlayConfig,
                 desk newDesk: DeskChrome? = nil) {
        let renamed = title.string != text
        title.string = text
        tagTitle = text
        windowBounds = window.bounds
        windowID = window.id
        pid = window.pid
        let deskChanged = newDesk != desk
        if deskChanged { setDesk(newDesk) }
        let a = window.bounds.height / max(1, window.bounds.width)
        let s = resizing ? size : min(CGFloat(config.viewer.size), max(maxSide, 120))
        let wantsChip = config.surfaces.viewerChip
        if wantsChip != chip { chip = wantsChip; expanded = !chip || hovered; aspect = 0 }
        if abs(a - aspect) > 0.01 || s != size || deskChanged || renamed { aspect = a; size = s; layout() }
        if config.viewer.corner != corner { corner = config.viewer.corner; placed = false }
        if !placed { place(); placed = true }
        showCursor(AgentCursorFeed.shared.state)
        guard !visible else { syncControl(); refreshHover(); return }
        visible = true
        if !offscreen { panel.orderFrontRegardless() }
        appearance(in: true)
        syncControl()
        refreshHover()
    }

    /// Hover from where the pointer really is. AppKit sends no mouseEntered when the card appears, grows or is re-laid
    /// out under a pointer that is already there (the cause of "click to control" doing nothing), and can send a stray
    /// mouseExited when a tracking area is replaced.
    private func refreshHover() {
        guard tracksPointer, visible else { return }
        let inside = panel.convertToScreen(card.frame).contains(NSEvent.mouseLocation)
        if inside != hovered { setHovered(inside) }
    }

    /// The input view saw the pointer move over the video: hovering, whatever the tracking area said.
    func pointerIsOver() { if !hovered { setHovered(true) } }

    /// The move button and background for a desk app (or none). A here ↔ desk change crossfades the button (0.18 s).
    private func setDesk(_ d: DeskChrome?) {
        let flipped = desk != nil && d != nil && desk?.here != d?.here
        desk = d
        if let d {
            move.configure(symbol: d.here ? "pip.enter" : "pip.exit",
                           label: d.here ? DeskText.sendBackShort : DeskText.bringHereShort,
                           help: d.here ? DeskText.sendBackHelp(d.app) : DeskText.bringHereHelp(d.app),
                           animated: flipped && visible && !reduceMotion)
        }
        move.isHidden = d == nil
        footer.isHidden = !showsFooter
        CATransaction.begin(); CATransaction.setDisableActions(true)
        video.backgroundColor = Self.videoBackground(desk: d.map { !$0.here } ?? false)
        ring.borderColor = Self.ringColor
        CATransaction.commit()
    }

    func dismiss() {
        guard visible else { return }
        releaseControl()
        visible = false
        syncControl()
        appearance(in: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.visible else { return }
                self.panel.orderOut(nil)
                self.video.contents = nil
                self.lastFrame = nil
                self.cursor.isHidden = true
                self.placed = false  // reappear at the default corner next turn
                // A chip comes back collapsed even if it was hovered when the turn ended (no mouseExited then).
                self.hovered = false
                self.collapseWork?.cancel(); self.collapseWork = nil
                if self.chip && self.expanded { self.expanded = false; self.setStrip(false); self.layout() }
            }
        }
    }

    /// Show / hide: scale 0.72 ↔ 1 (spring 185/18), opacity 0 ↔ 1 (0.2 s in,
    /// 0.22 s out), Gaussian blur 18 ↔ 0; group capped at 0.28 s in / 0.24 s out. Reduce Motion: the fade alone.
    private func appearance(in entering: Bool) {
        let scale = CASpringAnimation(keyPath: "transform.scale")
        scale.mass = 1; scale.stiffness = 185; scale.damping = 18
        scale.fromValue = entering ? 0.72 : 1; scale.toValue = entering ? 1 : 0.72
        scale.duration = min(scale.settlingDuration, entering ? 0.28 : 0.24)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = entering ? 0 : 1; fade.toValue = entering ? 1 : 0
        fade.duration = entering ? 0.2 : 0.22
        fade.timingFunction = CAMediaTimingFunction(name: entering ? .easeOut : .easeIn)
        let blurFilter = CIFilter(name: "CIGaussianBlur")!
        blurFilter.name = "blur"
        blurFilter.setValue(0, forKey: kCIInputRadiusKey)
        card.filters = [blurFilter]
        let blur = CABasicAnimation(keyPath: "filters.blur.inputRadius")
        blur.fromValue = entering ? 18 : 0; blur.toValue = entering ? 0 : 18
        blur.duration = entering ? 0.28 : 0.24
        blur.timingFunction = fade.timingFunction
        let group = CAAnimationGroup()
        group.animations = reduceMotion ? [fade] : [scale, fade, blur]
        group.duration = entering ? 0.28 : 0.24
        group.fillMode = .forwards
        group.isRemovedOnCompletion = entering
        card.opacity = entering ? 1 : 0
        card.add(group, forKey: "appearance")
    }

    /// Hover: the strip (title + buttons) on an expanded viewer; a chip expands now and collapses 0.6 s after leaving.
    func setHovered(_ on: Bool) {
        if resizing, !on { return }  // the pointer runs ahead of the card during a corner drag
        // A drag that started inside keeps control until the button comes up (VideoInputView calls back then).
        if !on, control.isControlling, NSEvent.pressedMouseButtons != 0 { return }
        if !on, tracksPointer, panel.convertToScreen(card.frame).contains(NSEvent.mouseLocation) { return }  // stray exit
        hovered = on
        if chip {
            collapseWork?.cancel(); collapseWork = nil
            if on, !expanded { expanded = true; layout(animated: !reduceMotion) }
            if !on, expanded {
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, !self.hovered, self.chip else { return }
                        self.expanded = false
                        self.syncControl()
                        self.layout(animated: !self.reduceMotion)
                    }
                }
                collapseWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
            }
        }
        setStrip(on && expanded)
        syncControl(hover: on)
    }

    private func setStrip(_ on: Bool) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            title.animator().alphaValue = on ? 1 : 0
            close.animator().alphaValue = on ? 1 : 0
            move.animator().alphaValue = on ? 1 : 0
        }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = fog.presentation()?.opacity ?? fog.opacity
        fog.opacity = on ? 1 : 0
        a.duration = 0.15
        fog.add(a, forKey: "opacity")
        applyControlVisuals(animated: true)
    }

    // MARK: Stepping in

    /// Re-derives whether the app can be controlled now and reports a change of who has it.
    private func syncControl(hover: Bool? = nil) {
        let was = control.isControlling
        control.available = visible && expanded && desk?.here == false && onInput != nil
        if let hover { control.handle(.hover(hover)) } else if control.available, hovered, control.phase == .off {
            control.handle(.hover(true))
        }
        finishControlChange(was)
    }

    private func finishControlChange(_ was: Bool) {
        let now = control.isControlling
        if was != now {
            onControl?(now)
            if now { NSAccessibility.post(element: panel, notification: .announcementRequested,
                                          userInfo: [.announcement: DeskText.controlling(desk?.app ?? title.string),
                                                     .priority: NSAccessibilityPriorityLevel.high.rawValue]) }
        }
        applyControlVisuals(animated: visible)
    }

    /// A click in the video that is not forwarded (not controlling yet): it takes control.
    func videoClicked() {
        let was = control.isControlling
        if !hovered { hovered = true; setStrip(expanded) }
        control.handle(.click)
        finishControlChange(was)
    }

    /// Esc, the footer, the move button, the viewer hiding: give the app back.
    func releaseControl() {
        guard control.isControlling else { return }
        control.handle(.escape)
        if !hovered { control.handle(.hover(false)) }
        finishControlChange(true)
    }

    /// The button came up after a forwarded drag: if the pointer ended outside, that is a hover exit.
    func pressEnded() {
        if !panel.convertToScreen(card.frame).contains(NSEvent.mouseLocation) { setHovered(false) }
    }
    var cardOnScreen: CGRect { panel.convertToScreen(card.frame) }

    /// Forwards a pointer event over the video (only while controlling), at the global point it shows.
    func videoEvent(_ e: NSEvent, at p: CGPoint) {
        guard control.isControlling, let g = DeskViewMapping.global(p, box: video.bounds, source: windowBounds) else { return }
        onInput?(e, g)
    }

    var controlPhase: DeskControl.Phase { control.phase }
    /// Where forwarding never happens: the strip (title, buttons) is the panel's.
    var stripHeight: CGFloat { expanded ? Self.strip : 0 }

    /// Ring, dim, footer and cursor for the control phase: ≤ 0.15 s ease-out.
    func applyControlVisuals(animated: Bool) {
        let phase = control.phase
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.15)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        ring.opacity = phase == .controlling ? 1 : 0
        hoverDim.opacity = hovered && expanded && phase != .controlling ? 1 : 0
        CATransaction.commit()
        footer.set(phase == .controlling ? .controlling : hovered && canControl ? .hover : .rest, app: desk?.app ?? "",
                   animated: animated)
        input.updateCursor()
        showCursor(AgentCursorFeed.shared.state)
    }

    /// Frames shown since the panel was made (the live desk check).
    private(set) var frameCount = 0

    private(set) var lastFrame: IOSurface?

    func show(frame surface: IOSurface) {
        frameCount += 1
        lastFrame = surface
        CATransaction.begin(); CATransaction.setDisableActions(true)
        video.contents = surface
        CATransaction.commit()
    }

    /// The agent cursor inside the video: the hotspot mapped from screen points into the aspect-fit
    /// video rect, scaled with the video (never below 0.6 so it stays legible). Hidden while the user controls the app.
    private func showCursor(_ s: AgentCursorFeed.State?) {
        CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }
        guard visible, !control.isControlling, let s, s.pid == pid, s.config.viewer.showCursor, s.config.cursor.enabled,
              windowBounds.width > 0, windowBounds.contains(s.point) else { cursor.isHidden = true; return }
        let k = DeskViewMapping.fit(windowBounds, in: video.bounds).scale
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        cursor.apply(s.config, size: max(0.6, min(1, k * 1.6)), contentsScale: panel.backingScaleFactor, dark: dark)
        cursor.position = DeskViewMapping.video(s.point, box: video.bounds, source: windowBounds)
        cursor.setPose(s.pose)
        cursor.setPress(s.press)
        cursor.setTrail(s.trail, animated: !reduceMotion)
        cursor.isHidden = false
    }

    /// The source aspect fitted into a `size` square.
    static func displaySize(aspect a: CGFloat, size s: CGFloat) -> CGSize {
        a <= 1 ? CGSize(width: s, height: (s * a).rounded()) : CGSize(width: (s / a).rounded(), height: s)
    }

    /// The card inside a panel of `panelSize`, pinned to `corner` (it grows away from the screen corner).
    static func cardFrame(_ v: CGSize, in panelSize: CGSize, corner: OverlayConfig.Corner, pad p: CGFloat = pad) -> CGRect {
        let right = corner == .bottomRight || corner == .topRight, top = corner == .topLeft || corner == .topRight
        return CGRect(x: right ? panelSize.width - p - v.width : p, y: top ? panelSize.height - p - v.height : p,
                      width: v.width, height: v.height)
    }

    /// The panel is always sized for the expanded viewer; the card is the chip or the full video inside it.
    private func layout(animated: Bool = false) {
        let full = Self.displaySize(aspect: aspect, size: size), p = Self.pad
        let v = expanded ? full : Self.displaySize(aspect: aspect, size: min(Self.chipSide, size))
        // The footer is part of the expanded card for an app on its desk; the chip has none.
        let foot = showsFooter ? DeskFooter.height : 0, cardFoot = expanded ? foot : 0
        var f = panel.frame
        let h = full.height + foot + 2 * p, w = full.width + 2 * p
        if f.width != w || f.height != h {
            if corner == .topLeft || corner == .topRight { f.origin.y += f.height - h }  // keep the top edge
            if corner == .bottomRight || corner == .topRight { f.origin.x += f.width - w }  // keep the right edge
            f.size = CGSize(width: w, height: h)
            panel.setFrame(f, display: true)
        }
        let cf = Self.cardFrame(CGSize(width: v.width, height: v.height + cardFoot), in: f.size, corner: corner)
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.2)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1))
        card.frame = cf
        card.shadowPath = CGPath(roundedRect: CGRect(origin: .zero, size: cf.size), cornerWidth: Self.radius,
                                 cornerHeight: Self.radius, transform: nil)
        clip.frame = card.bounds
        video.frame = CGRect(x: 0, y: cardFoot, width: cf.width, height: v.height)
        footer.content.frame = CGRect(x: 0, y: 0, width: cf.width, height: cardFoot)
        ring.frame = card.bounds
        hoverDim.frame = video.bounds
        fog.frame = CGRect(x: 0, y: v.height - Self.strip - 14, width: v.width, height: Self.strip + 14)
        fitTag(width: v.width - 12)
        tag.position = CGPoint(x: 6 + tag.bounds.width / 2, y: 6 + tag.bounds.height / 2)
        tag.opacity = chip && !expanded ? 1 : 0
        CATransaction.commit()
        contentView.hoverRect = cf
        input.frame = CGRect(x: cf.minX, y: cf.minY + cardFoot, width: cf.width, height: v.height)
        footer.frame = CGRect(x: cf.minX, y: cf.minY, width: cf.width, height: cardFoot)
        footer.isHidden = cardFoot == 0
        // The strip: name, move (desk apps), close; buttons keep 24 pt targets, the label and then the name give way.
        let s = StripLayout.compute(width: v.width, height: cf.height, titleWidth: title.fullWidth,
                                    labelWidth: desk == nil ? nil : move.labelWidth)
        func place(_ r: CGRect) -> CGRect { r.offsetBy(dx: cf.minX, dy: cf.minY) }
        close.frame = place(s.close)
        if let m = s.move { move.frame = place(m); move.showsLabel = s.moveShowsLabel }
        title.isHidden = s.title == nil
        if let t = s.title { title.frame = place(t) }
        for grip in grips {
            let k = ResizeGrip.side, c = grip.corner
            grip.frame = CGRect(x: c.left ? cf.minX : cf.maxX - k, y: c.top ? cf.maxY - k : cf.minY, width: k, height: k)
            grip.isHidden = !expanded
        }
        showCursor(AgentCursorFeed.shared.state)
    }

    /// The chip's tag: "<app> · live", else "<app>", else "live", whichever fits the chip whole.
    private func fitTag(width: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [.font: Brand.mono(9), .foregroundColor: NSColor(white: 1, alpha: 0.9)]
        let options = [tagTitle + " · live", tagTitle, "live"].map { NSAttributedString(string: $0, attributes: attrs) }
        let tagString = options.first { ceil($0.size().width) + 9 <= width } ?? options[2]
        let ts = tagString.size()
        tagText.string = tagString
        tagText.contentsScale = panel.backingScaleFactor
        tagText.frame = CGRect(x: 4, y: 1.5, width: ceil(ts.width) + 1, height: ceil(ts.height))
        tag.bounds = CGRect(x: 0, y: 0, width: ceil(ts.width) + 9, height: ceil(ts.height) + 3)
    }

    /// The configured corner of the screen the user is on.
    private func place() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame, f = panel.frame, m: CGFloat = 16 - Self.pad
        let x = corner == .bottomLeft || corner == .topLeft ? vf.minX + m : vf.maxX - f.width - m
        let y = corner == .bottomLeft || corner == .bottomRight ? vf.minY + m : vf.maxY - f.height - m
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    /// UI demo: the chip and the expanded viewer over a fake window, offscreen (`glance-chip.png`, `glance-expanded.png`).
    static func demoSnapshot(to out: URL) {
        let fake = NSImage(size: NSSize(width: 800, height: 520), flipped: true) { r in
            NSColor(white: 0.98, alpha: 1).setFill(); r.fill()
            NSColor(white: 0.92, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: 800, height: 52).fill()
            NSColor(white: 0.8, alpha: 1).setFill()
            for i in 0..<9 { NSRect(x: 60, y: 100 + CGFloat(i) * 40, width: CGFloat(520 - (i % 3) * 90), height: 12).fill() }
            NSColor(srgbRed: 0.36, green: 0.18, blue: 0.84, alpha: 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: 600, y: 440, width: 140, height: 40), xRadius: 8, yRadius: 8).fill()
            return true
        }
        for (name, hovered) in [("chip", false), ("expanded", true)] {
            let v = ViewerPanel(onClose: {})
            v.offscreen = true
            v.tracksPointer = false
            var config = OverlayConfig()
            config.presence = .menubar
            v.present(title: "TextEdit", icon: nil, window: Windows.Entry(id: 0, pid: 0, bounds: CGRect(x: 0, y: 0, width: 800, height: 520),
                                                                       onScreen: true), config: config)
            v.panel.alphaValue = 0.01
            v.card.removeAllAnimations()
            v.card.opacity = 1
            v.video.contents = fake.cgImage(forProposedRect: nil, context: nil, hints: nil)
            if hovered { v.expanded = true; v.layout(); v.setStrip(true); v.fog.removeAllAnimations() }
            v.title.alphaValue = hovered ? 1 : 0
            v.close.alphaValue = hovered ? 1 : 0
            let root = v.contentView!
            // Desk behind it, so the hairline and shadow show.
            root.layer?.backgroundColor = CGColor(srgbRed: 0.9, green: 0.91, blue: 0.93, alpha: 1)
            try? root.layerPNG(scale: 2)?.write(to: out.appendingPathComponent("glance-\(name).png"))
            v.panel.orderOut(nil)
        }
    }

    /// UI demo `desk`: the desk viewer's states offscreen, each as `desk-<state>-<light|dark>.png` at 2x (and the hover
    /// state at 1x), plus `desk-sheet-<look>.png` with all of them. Fake app windows stand in for the stream.
    static func deskDemo(to out: URL, dark: Bool) {
        let look = dark ? "dark" : "light"
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        struct Shot { var name: String; var desk: DeskChrome?; var hovered: Bool; var control: Bool; var size: Double
                      var art: DemoArt.Scene; var chip = false }
        let calc = DeskChrome(app: "Calculator", here: false)
        let shots: [Shot] = [
            Shot(name: "chip", desk: calc, hovered: false, control: false, size: 320, art: .calculator, chip: true),
            Shot(name: "idle", desk: calc, hovered: false, control: false, size: 320, art: .calculator),
            Shot(name: "hover", desk: calc, hovered: true, control: false, size: 320, art: .calculator),
            Shot(name: "controlling", desk: calc, hovered: true, control: true, size: 320, art: .calculator),
            Shot(name: "here", desk: .init(app: "Calculator", here: true), hovered: true, control: false, size: 320, art: .calculator),
            Shot(name: "whole-desk", desk: .init(app: "Dictionary", here: false, whole: true), hovered: true, control: false,
                 size: 360, art: .twoWindows),
            Shot(name: "smallest", desk: calc, hovered: true, control: false, size: 120, art: .calculator),
            Shot(name: "smallest-controlling", desk: calc, hovered: true, control: true, size: 120, art: .calculator),
            Shot(name: "wide-small", desk: .init(app: "Dictionary", here: false), hovered: true, control: false, size: 200,
                 art: .dictionary),
        ]
        var tiles: [(String, NSImage)] = []
        for s in shots {
            let v = ViewerPanel(onClose: {})
            v.offscreen = true
            v.tracksPointer = false
            v.onInput = { _, _ in }
            let image = DemoArt.image(s.art, dark: dark)
            var config = OverlayConfig()
            config.presence = s.chip ? .menubar : .banner
            config.viewer.size = s.size
            v.present(title: s.desk?.app ?? "", icon: nil,
                      window: Windows.Entry(id: 1, pid: 0, bounds: CGRect(origin: .zero, size: image.size), onScreen: true),
                      config: config, desk: s.desk)
            v.panel.alphaValue = 0.01
            v.card.removeAllAnimations()
            v.card.opacity = 1
            v.video.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            if s.hovered { v.setHovered(true) }
            if s.control { v.videoClicked() }
            v.applyControlVisuals(animated: false)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            for b in [v.title, v.close, v.move] as [NSView] {
                b.alphaValue = s.hovered ? 1 : 0
                b.layer?.opacity = s.hovered ? 1 : 0
            }
            for l in [v.fog, v.ring, v.hoverDim, v.card, v.video] as [CALayer] { l.removeAllAnimations() }
            CATransaction.commit()
            let root = v.contentView!
            root.layer?.backgroundColor = (dark ? RGBA(hex: "#2b2d31")! : RGBA(hex: "#e6e8ec")!).cgColor
            root.layoutSubtreeIfNeeded()
            root.display()
            CATransaction.flush()
            for scale in s.name == "hover" ? [2.0, 1.0] : [2.0] {
                guard let png = root.layerPNG(scale: scale) else { continue }
                let suffix = scale == 1 ? "-1x" : ""
                try? png.write(to: out.appendingPathComponent("desk-\(s.name)-\(look)\(suffix).png"))
                if scale == 2, let img = NSImage(data: png) { tiles.append((s.name, img)) }
            }
            v.onControl = nil
            v.panel.orderOut(nil)
        }
        DemoArt.sheet(tiles, dark: dark).flatMap { try? $0.write(to: out.appendingPathComponent("desk-sheet-\(look).png")) }
    }
}

private final class KeylessPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Draggable content view that reports hover over the video card.
private final class HoverView: NSView {
    var onHover: ((Bool) -> Void)?
    var hoverRect: CGRect = .zero { didSet { updateTrackingAreas() } }
    private var area: NSTrackingArea?
    override var mouseDownCanMoveWindow: Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: hoverRect, options: [.mouseEnteredAndExited, .activeAlways], owner: self)
        addTrackingArea(a)
        area = a
    }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
    override func hitTest(_ point: NSPoint) -> NSView? {
        hoverRect.contains(convert(point, from: superview)) ? super.hitTest(point) : nil  // shadow margin is click-through
    }
}

/// An invisible 14 pt square on a corner of the video: dragging it resizes the viewer. It opts out of
/// window dragging, so the rest of the video still moves the panel.
private final class ResizeGrip: NSView {
    enum Corner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
        var left: Bool { self == .topLeft || self == .bottomLeft }
        var top: Bool { self == .topLeft || self == .topRight }
    }
    enum Phase { case began, moved, ended }
    static let side: CGFloat = 14
    let corner: Corner
    var onDrag: ((Phase) -> Void)?

    init(_ corner: Corner) {
        self.corner = corner
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { nil }

    private var cursor: NSCursor {
        if #available(macOS 15.0, *) {
            let position: NSCursor.FrameResizePosition = switch corner {
            case .topLeft: .topLeft
            case .topRight: .topRight
            case .bottomLeft: .bottomLeft
            case .bottomRight: .bottomRight
            }
            return NSCursor.frameResize(position: position, directions: .all)
        }
        return .crosshair
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { cursor.set() }
    override func mouseExited(with event: NSEvent) { if NSEvent.pressedMouseButtons == 0 { NSCursor.arrow.set() } }
    override func mouseDown(with event: NSEvent) { onDrag?(.began) }
    override func mouseDragged(with event: NSEvent) { cursor.set(); onDrag?(.moved) }
    override func mouseUp(with event: NSEvent) { onDrag?(.ended); NSCursor.arrow.set() }
}

// MARK: - Stream

/// One SCStream of a single window (desktop-independent filter, so overlays and the viewer itself are
/// never in it), ≤ 30 fps, frames delivered on the main thread as IOSurfaces.
@MainActor final class WindowStream {
    let windowID: CGWindowID
    private var stream: SCStream?
    private let sink: FrameSink
    private var stopped = false

    init(windowID: CGWindowID, size: CGSize, onFrame: @escaping @MainActor (IOSurface) -> Void) {
        self.windowID = windowID
        sink = FrameSink(onFrame)
        Task { @MainActor in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard !stopped, let window = content.windows.first(where: { $0.windowID == windowID }) else { return }
                let cfg = SCStreamConfiguration()
                cfg.width = Int(size.width); cfg.height = Int(size.height)
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.showsCursor = false
                cfg.queueDepth = 4
                cfg.scalesToFit = true
                cfg.preservesAspectRatio = true
                cfg.ignoreShadowsSingleWindow = true
                let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: cfg, delegate: nil)
                try s.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.queue)
                try await s.startCapture()
                if stopped { try? await s.stopCapture() } else { stream = s }
            } catch {
                FileHandle.standardError.write(Data("tcu viewer: stream for window \(windowID) failed: \(error)\n".utf8))
            }
        }
    }

    func stop() {
        stopped = true
        if let s = stream { Task { try? await s.stopCapture() } }
        stream = nil
    }
}

final class FrameSink: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "tcu.viewer.frames")
    private let onFrame: @MainActor (IOSurface) -> Void
    init(_ onFrame: @escaping @MainActor (IOSurface) -> Void) { self.onFrame = onFrame }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb),
              let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        let box = UncheckedBox(surface)
        let onFrame = self.onFrame
        DispatchQueue.main.async { MainActor.assumeIsolated { onFrame(box.value) } }
    }
}

struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

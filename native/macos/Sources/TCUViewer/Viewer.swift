import AppKit
import CoreMedia
import ImageIO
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
    @MainActor private var deck = ViewerDeck()
    private struct BrowserPreview {
        let host: Int32
        let name: String
        let image: CGImage
        let reveal: @Sendable (Int32, UUID) async -> Bool
    }
    @MainActor private var previews: [UUID: BrowserPreview] = [:]
    @MainActor private var displayed: ViewerDeck.ID?
    @MainActor private var current: AppRef?
    @MainActor private(set) var panel: ViewerPanel?
    @MainActor private var stream: WindowStream?
    @MainActor private var deskStream: DeskStream?
    @MainActor private var observing = false
    /// While a desk is on view: windows opening, closing or moving there are picked up without an agent event.
    @MainActor private var deskTimer: Timer?
    @MainActor private var desk: DeskPlacement?
    @MainActor private var moving = false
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
            deck.update(app)
        case .sessionEnded(let app):
            deck.end(session: app.session, app: app.pid)
        case .turnEnded(let session):
            if let session { deck.end(session: session) } else { deck = ViewerDeck() }
            if deck.cards.isEmpty { policy.endTurn() }
        case .stoppedByUser:
            deck = ViewerDeck()
            policy.endTurn()
        case .actionFailed:
            return
        }
        previews = previews.filter { ticket, _ in deck.cards.contains { $0.id == .tab(ticket) } }
        evaluate()
    }

    /// Keep a bounded thumbnail per tab, in memory for the owning turn only.
    @MainActor func preview(_ request: TCUBrowserPreviewRequest, host: Int32, session: String,
                            reveal: @escaping @Sendable (Int32, UUID) async -> Bool) {
        let ticket = request.ticket
        if let previous = previews[ticket], previous.host != host { return }
        guard let data = request.data else {
            previews[ticket] = nil
            deck.remove(.tab(ticket))
            evaluate()
            return
        }
        policy.configMode = OverlayConfig.current().viewer.mode
        guard !deck.hidden.contains(.tab(ticket)),
              policy.shouldShow(hasSession: true, appVisibleToUser: false, canCapture: true),
              data.count <= 5_000_000, data.starts(with: [0xff, 0xd8]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1200
              ] as CFDictionary) else { return }
        if previews[ticket] == nil, previews.count >= 12,
           let oldest = deck.cards.first(where: { $0.app == nil && $0.id != displayed }),
           case .tab(let old) = oldest.id {
            deck.remove(oldest.id)
            previews[old] = nil
        }
        previews[ticket] = BrowserPreview(host: host, name: String(request.name.prefix(80)), image: image, reveal: reveal)
        deck.update(tab: ticket, session: session)
        evaluate()
    }

    /// `TCUViewerRequest`: force show/hide (or back to auto) for the rest of the turn.
    @MainActor public func request(mode: TCUViewerRequest.Mode, app: AppRef?) {
        policy.forced = mode
        if mode == .show { policy.closedForTurn = false; deck.resetSelection() }
        if let app { deck.update(app); deck.select(.app(app.pid)) }
        evaluate(ignoreHold: app != nil)
    }

    @MainActor func configChanged() { if !deck.cards.isEmpty { evaluate() } }

    private struct Candidate {
        let id: ViewerDeck.ID
        let name: String
        let app: AppRef?
        let window: Windows.Entry
    }

    @MainActor func evaluate(ignoreHold: Bool = false) {
        startObservingWorkspace()
        let config = OverlayConfig.current()
        policy.configMode = config.viewer.mode
        guard !deck.cards.isEmpty else { hide(); return }
        let capture = deck.cards.contains { $0.app != nil } && CGPreflightScreenCaptureAccess()
        let windows = capture ? Windows.list(.optionAll) : []
        let visible = deck.cards.compactMap { card -> Candidate? in
            guard !deck.hidden.contains(card.id) else { return nil }
            if case .tab(let ticket) = card.id, let preview = previews[ticket],
               policy.shouldShow(hasSession: true, appVisibleToUser: false, canCapture: true) {
                let size = CGSize(width: preview.image.width, height: preview.image.height)
                let window = Windows.Entry(id: 0, pid: 0, bounds: CGRect(origin: .zero, size: size), onScreen: false)
                return Candidate(id: card.id, name: preview.name, app: nil, window: window)
            }
            guard let app = card.app else { return nil }
            let mine = windows.filter { $0.pid == app.pid }
            guard let window = mine.first(where: { $0.id == app.windowID }) ?? mine.first(where: \.onScreen) ?? mine.first,
                  policy.shouldShow(hasSession: true, appVisibleToUser: visibleToUser(window), canCapture: capture)
            else { return nil }
            let name = NSRunningApplication(processIdentifier: app.pid)?.localizedName ?? app.bundleIdentifier
            return Candidate(id: card.id, name: name, app: app, window: window)
        }
        let ids = visible.map(\.id)
        let hold = !ignoreHold && (moving || panel?.isBrowsing == true)
        guard let id = deck.selection(in: ids, holding: hold ? displayed : nil),
              let index = ids.firstIndex(of: id) else { hide(); return }
        let candidate = visible[index]
        if displayed != id {
            panel?.releaseControl()
            stopCapture()
            displayed = id
        }
        current = candidate.app
        var window = candidate.window
        let placement = current.flatMap { DeskPlacement.of($0.pid) }
        var content: DeskViewContent?
        if let placement, !placement.here, let app = current {
            let mine = windows.filter { $0.onScreen && $0.pid == app.pid && placement.bounds.intersects($0.bounds) }
            let ordered = mine.filter { $0.id == window.id } + mine.filter { $0.id != window.id }
            content = DeskViewContent.choose(focus: window.id, windows: ordered.map { .init(id: $0.id, bounds: $0.bounds) },
                                             desk: placement.bounds)
            switch content {
            case .window(let id, _)?: window = mine.first { $0.id == id } ?? window
            case .desk(let r)?: window = Windows.Entry(id: window.id, pid: app.pid, bounds: r, onScreen: true)
            case nil: break
            }
        }
        desk = content == nil ? nil : placement
        let panel = self.panel ?? ViewerPanel { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let id = self.displayed else { return }
                self.deck.dismiss(id)
                self.evaluate()
            }
        }
        panel.onSelect = { [weak self] index in
            guard let self, ids.indices.contains(index), self.deck.cards.contains(where: { $0.id == ids[index] }) else { return }
            self.deck.select(ids[index])
            self.evaluate(ignoreHold: true)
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
        panel.present(title: candidate.name, window: window, config: config,
                      desk: chrome(placement, content, name: candidate.name),
                      page: .init(titles: visible.map(\.name), index: index))
        if case .tab(let ticket) = id {
            panel.showPreview(previews[ticket]?.image)
            return
        }
        if let content, let placement {
            stream?.stop(); stream = nil
            let crop = content.source.offsetBy(dx: -placement.bounds.minX, dy: -placement.bounds.minY)
            if let s = deskStream, s.displayID == placement.displayID, s.pids == placement.pids {
                s.update(crop: crop, size: panel.videoPixelSize)
            } else {
                deskStream?.stop()
                deskStream = DeskStream(displayID: placement.displayID, pids: placement.pids, crop: crop,
                                        size: panel.videoPixelSize) { [weak self] surface in
                    guard let self, self.displayed == id, self.deskStream != nil else { return }
                    self.panel?.show(frame: surface)
                }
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
                let windowID = window.id
                stream = WindowStream(windowID: windowID, size: panel.videoPixelSize) { [weak self] surface in
                    guard let self, self.displayed == id, self.stream?.windowID == windowID else { return }
                    self.panel?.show(frame: surface)
                }
            }
        }
    }

    /// Placement determines the move action. Forwarding also needs a usable desk capture.
    @MainActor private func chrome(_ p: DeskPlacement?, _ content: DeskViewContent?, name: String) -> ViewerPanel.DeskChrome? {
        guard let p else { return nil }
        let whole = if case .desk? = content { true } else { false }
        return ViewerPanel.DeskChrome(app: name, here: p.here, whole: whole, interactive: content != nil)
    }

    @MainActor private func hide() {
        guard displayed != nil else { return }
        panel?.releaseControl()
        stopCapture()
        displayed = nil
        current = nil
        panel?.dismiss()
    }

    @MainActor private func stopCapture() {
        stream?.stop(); stream = nil
        deskStream?.stop(); deskStream = nil
        deskTimer?.invalidate(); deskTimer = nil
        desk = nil
        panel?.showPreview(nil)
    }

    // MARK: Desk controls

    /// A shared window can be brought forward, too. Only a desk app has a Send Back destination.
    @MainActor private func moveCurrent() {
        guard !moving else { return }
        if case .tab(let ticket) = displayed, let preview = previews[ticket] {
            moving = true
            Task { @MainActor in
                let success = await preview.reveal(preview.host, ticket)
                self.moving = false
                guard self.previews[ticket] != nil else { return }
                if success {
                    self.deck.dismiss(.tab(ticket))
                    self.evaluate()
                } else if self.displayed == .tab(ticket) {
                    self.panel?.showRetry()
                }
            }
            return
        }
        guard let app = current, let panel, panel.pid == app.pid else { return }
        let sendBack = panel.desk?.here == true
        let windowID = panel.windowID
        panel.releaseControl()
        moving = true
        Task { @MainActor in
            defer { self.moving = false; self.evaluate() }
            if sendBack {
                await DeskManager.shared.sendBack(pid: app.pid)
            } else if !(await DeskManager.shared.bringHere(pid: app.pid, windowID: windowID)) {
                DeskManager.shared.reportMoveFailure(pid: app.pid)
            }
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
        NotificationCenter.default.addObserver(forName: DeskManager.placementChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.configChanged() }
        }
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.configChanged() }
            }
        }
    }
}

/// An app's desk (TCUDesk), as the viewer needs it.
struct DeskPlacement: Equatable {
    var displayID: CGDirectDisplayID
    /// Global top-left points.
    var bounds: CGRect
    /// Restrict capture and input to the selected app, even on a shared desk.
    var pids: Set<Int32>
    /// This app was brought to the user's display.
    var here: Bool

    @MainActor static func of(_ pid: Int32) -> DeskPlacement? {
        guard !DeskManager.shared.isEmpty else { return nil }  // no desk: nothing to read (status() loads the config)
        for d in DeskManager.shared.status().desks {
            guard let app = d.apps.first(where: { $0.pid == pid }) else { continue }
            return DeskPlacement(displayID: d.displayID, bounds: d.bounds,
                                 pids: [pid], here: app.here)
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

}

// MARK: - Panel

/// Non-activating, edge-to-edge PiP. Paging and window actions float above the preview
/// on hover and get out of the way completely while forwarding input.
@MainActor final class ViewerPanel: NSObject {
    static let radius: CGFloat = 15, pad: CGFloat = 24, chipSide: CGFloat = 120
    /// A desk app's chrome: `here` once brought to the user's display; `whole` when the video shows several of the
    /// agent's windows together.
    struct DeskChrome: Equatable { var app: String; var here: Bool; var whole = false; var interactive = true }

    private let panel = KeylessPanel.viewer()
    // WindowServer picks a window before AppKit hit-tests its views. Keep every
    // pixel outside the picture in a separate, permanently click-through window.
    let backdrop = KeylessPanel.viewer()
    private let shadow = CALayer()
    private let card = CALayer()
    private let clip = CALayer()
    private let video = CALayer()
    private let backs = [CALayer(), CALayer()]
    struct Page: Equatable {
        var titles: [String] = []
        var index = 0
        var multiple: Bool { titles.count > 1 }
    }
    private var page = Page()
    var onSelect: ((Int) -> Void)?
    private var menuSelection: ((Int) -> Void)?
    var isBrowsing: Bool { hovered || resizing || isControlling }
    private let previous = StripButton(symbol: "chevron.left", label: nil, help: "Previous preview")
    private let next = StripButton(symbol: "chevron.right", label: nil, help: "Next preview")
    private let center = StripButton(symbol: "square.stack", label: nil, help: "Choose preview")
    private let cursor = CursorLayer()
    private let tag = CALayer(), tagText = CATextLayer()
    private var tagTitle = ""
    private let ring = CALayer()        // controlling: a focus ring just inside the card’s edge
    private var size: CGFloat = 320
    /// The user is dragging a corner: the config's size is ignored until they let go.
    private var resizing = false
    var onResized: (() -> Void)?
    /// The move button brings a window forward or returns it to its desk.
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
    /// Glance mode (`menubar` presence) stays compact until clicked.
    private(set) var chip = false
    private(set) var expanded = true
    private var hovered = false
    private var collapseWork: DispatchWorkItem?
    private var sizeAnimation: Timer?
    private(set) var windowBounds: CGRect = .zero   // what the video shows, global top-left points
    private(set) var windowID: CGWindowID = 0
    private(set) var pid: Int32 = 0
    private(set) var desk: DeskChrome?
    private var control = DeskControl()
    /// Offscreen snapshots set hover themselves; live, it also follows where the pointer really is.
    var tracksPointer = true
    /// Offscreen snapshots: never ordered on screen.
    var offscreen = false
    private var contentView: HoverView!, close: StripButton!, move: StripButton!, input: VideoInputView!

    var isControlling: Bool { control.isControlling }
    var canExpand: Bool { visible && chip && !expanded }
    /// The app can be stepped into now (on its desk, viewer shown and expanded).
    var canControl: Bool { control.available }
    private var interactive: Bool { desk.map { !$0.here && $0.interactive } ?? false }
    var isVisible: Bool { visible }
    /// The live desk check drives the real input path: the input view, and where the video sits in the panel's window.
    var probe: (input: VideoInputView, videoBox: CGRect, card: CGRect, windowNumber: Int) {
        (input, video.bounds, card.frame, panel.windowNumber)
    }
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init(onClose: @escaping @Sendable () -> Void) {
        super.init()
        backdrop.ignoresMouseEvents = true
        backdrop.isMovable = false
        let decoration = NSView()
        decoration.wantsLayer = true
        backdrop.contentView = decoration

        let root = HoverView()
        root.wantsLayer = true
        root.autoresizingMask = [.width, .height]
        root.onAppearance = { [weak self] in
            guard let self, self.visible else { return }
            self.setDesk(self.desk)
            self.layout()
        }
        root.onHover = { [weak self] in self?.setHovered($0) }
        panel.contentView = root
        contentView = root

        shadow.backgroundColor = Self.videoBackground(desk: false)
        shadow.cornerCurve = .continuous
        shadow.cornerRadius = Self.radius
        shadow.shadowColor = CGColor(gray: 0, alpha: 1)
        shadow.shadowOpacity = 0.21
        shadow.shadowOffset = CGSize(width: 0, height: -4)
        shadow.shadowRadius = 12
        for back in backs.reversed() {
            back.cornerCurve = .continuous
            back.cornerRadius = Self.radius
            back.borderColor = CGColor(gray: 1, alpha: 0.36)
            back.borderWidth = 0.5
            back.shadowOpacity = 0.18
            back.shadowRadius = 4
            back.shadowOffset = CGSize(width: 0, height: -2)
            decoration.layer!.addSublayer(back)
        }
        decoration.layer!.addSublayer(shadow)
        root.layer!.addSublayer(card)

        video.contentsGravity = .resizeAspect
        video.backgroundColor = Self.videoBackground(desk: false)
        video.masksToBounds = true
        // One hairline around the picture.
        clip.cornerRadius = Self.radius
        clip.cornerCurve = .continuous
        clip.masksToBounds = true
        clip.borderWidth = 0.5
        clip.borderColor = CGColor(gray: 0, alpha: 0.18)  // hairline
        card.addSublayer(clip)
        clip.addSublayer(video)
        video.addSublayer(cursor)
        cursor.isHidden = true


        tag.backgroundColor = CGColor(gray: 0.04, alpha: 0.64)
        tag.cornerRadius = 8
        tag.opacity = 0
        tagText.contentsScale = 2
        tag.addSublayer(tagText)
        video.addSublayer(tag)

        ring.cornerRadius = Self.radius
        ring.cornerCurve = .continuous
        ring.borderWidth = 2
        ring.borderColor = Self.ringColor
        ring.opacity = 0
        card.addSublayer(ring)

        let input = VideoInputView()
        input.panel = self
        root.addSubview(input)
        self.input = input

        previous.onPress = { [weak self] in self?.pageBy(-1) }
        next.onPress = { [weak self] in self?.pageBy(1) }
        center.onPress = { [weak self] in self?.chooseCard() }
        for button in [previous, center, next] { root.addSubview(button) }

        let move = StripButton(symbol: "pip.exit", label: DeskText.bringHereShort, help: "Bring window here")
        move.onPress = { [weak self] in self?.onMove?() }
        root.addSubview(move)
        self.move = move

        let close = StripButton(symbol: "xmark", label: nil, help: "Hide preview for this turn")
        close.onPress = onClose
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

    static var ringColor: CGColor { NSColor.systemBlue.cgColor }

    private func pageBy(_ delta: Int) {
        guard page.multiple else { return }
        onSelect?((page.index + delta + page.titles.count) % page.titles.count)
    }

    private func chooseCard() {
        guard page.multiple else { videoClicked(); return }
        // The menu can run a nested event loop while cards are added or retired.
        menuSelection = onSelect
        defer { menuSelection = nil }
        let menu = NSMenu()
        for (i, name) in page.titles.enumerated() {
            let item = menu.addItem(withTitle: name, action: #selector(pickCard(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = page.index == i ? .on : .off
        }
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: center.bounds.maxY), in: center)
    }
    @objc private func pickCard(_ item: NSMenuItem) { menuSelection?(item.tag) }

    private func controls() {
        let show = expanded && hovered && !isControlling
        close.isHidden = !show
        move.isHidden = !show
        previous.isHidden = !show || !page.multiple || previous.frame.isEmpty
        next.isHidden = previous.isHidden
        center.isHidden = !show || (!page.multiple && !interactive) || center.frame.isEmpty
    }

    /// The largest side that still fits the screen the panel is on.
    private func maxSide(for aspect: CGFloat) -> CGFloat {
        let vf = (panel.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let a = max(aspect, 0.01)
        let height = vf.height
        let fit = a <= 1 ? min(vf.width, height / a) : min(height, vf.width * a)
        return max(120, min(CGFloat(OverlayConfig.Viewer.sizeRange.upperBound), fit - 32))
    }

    private var resizeAnchor = CGPoint.zero   // the card corner that stays put, in screen points

    /// A corner drag: the card follows the pointer, keeping its aspect and its opposite corner.
    private func resize(from g: ResizeGrip.Corner, _ phase: ResizeGrip.Phase) {
        let cardOnScreen = { [panel, card] in panel.convertToScreen(card.frame) }
        switch phase {
        case .began:
            sizeAnimation?.invalidate()
            sizeAnimation = nil
            let c = cardOnScreen()
            resizeAnchor = CGPoint(x: g.left ? c.maxX : c.minX, y: g.top ? c.minY : c.maxY)
            resizing = true
        case .moved:
            let p = NSEvent.mouseLocation, a = max(aspect, 0.01)
            let dx = abs(p.x - resizeAnchor.x), dy = abs(p.y - resizeAnchor.y)
            let wanted = a <= 1 ? max(dx, dy / a) : max(dy, dx * a)
            let s = max(CGFloat(OverlayConfig.Viewer.sizeRange.lowerBound), min(maxSide(for: a), wanted.rounded()))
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

    /// Pixel size to request from the stream: the expanded video at the display's backing scale (so opening a chip
    /// never shows a blurry frame).
    var videoPixelSize: CGSize {
        let s = panel.screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let v = Self.displaySize(aspect: max(aspect, 0.01), size: size)
        return CGSize(width: max(2, v.width * s), height: max(2, v.height * s))
    }

    func present(title text: String, window: Windows.Entry, config: OverlayConfig,
                 desk newDesk: DeskChrome? = nil, page newPage: Page = Page()) {
        let renamed = tagTitle != text || page != newPage
        page = newPage
        tagTitle = text
        windowBounds = window.bounds
        windowID = window.id
        pid = window.pid
        let deskChanged = newDesk != desk
        if deskChanged || renamed {
            setDesk(newDesk)
            let label = page.multiple ? "\(shortTitle)  \(page.index + 1)/\(page.titles.count)" : "Control"
            center.configure(symbol: page.multiple ? "square.stack" : "cursorarrow.click", label: label,
                             help: page.multiple ? "Choose preview" : DeskText.useItHelp(text), animated: false)
        }
        let a = window.bounds.height / max(1, window.bounds.width)
        if config.viewer.corner != corner { corner = config.viewer.corner; placed = false; aspect = 0 }
        let s = resizing ? size : min(CGFloat(config.viewer.size), max(maxSide(for: a), 120))
        let wantsChip = config.surfaces.viewerChip
        if wantsChip != chip { chip = wantsChip; expanded = !chip; aspect = 0 }
        if abs(a - aspect) > 0.01 || s != size || deskChanged || renamed { aspect = a; size = s; layout() }
        if !placed { place(); placed = true }
        showCursor(AgentCursorFeed.shared.state)
        guard !visible else { syncControl(); refreshHover(); return }
        visible = true
        if !offscreen {
            panel.alphaValue = 0
            backdrop.alphaValue = 0
            panel.orderFrontRegardless()
            if backdrop.parent == nil { panel.addChildWindow(backdrop, ordered: .below) }
            appearance(in: true)
        }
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

    func showRetry() {
        move.configure(symbol: "arrow.clockwise", label: "Try again", help: "Couldn’t bring this tab here", animated: false)
        layout()
    }

    /// A here ↔ desk change crossfades the button.
    private func setDesk(_ d: DeskChrome?) {
        let flipped = desk != nil && d != nil && desk?.here != d?.here
        desk = d
        let back = d?.here == true
        move.configure(symbol: back ? "pip.enter" : "pip.exit",
                       label: back ? DeskText.sendBackShort : DeskText.bringHereShort,
                       help: back ? DeskText.sendBackHelp(tagTitle) : DeskText.bringHereHelp(tagTitle),
                       animated: flipped && visible && !reduceMotion)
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
                if self.backdrop.parent != nil { self.panel.removeChildWindow(self.backdrop) }
                self.backdrop.orderOut(nil)
                self.panel.orderOut(nil)
                self.video.contents = nil
                self.lastFrame = nil
                self.cursor.isHidden = true
                self.placed = false  // reappear at the default corner next turn
                // A chip comes back collapsed even if it was hovered when the turn ended (no mouseExited then).
                self.hovered = false
                self.collapseWork?.cancel(); self.collapseWork = nil
                if self.chip && self.expanded { self.expanded = false; self.layout() }
            }
        }
    }

    /// Fade the whole panel together, including the AppKit controls. Disable hit testing
    /// immediately on dismissal so the fading window cannot intercept a second click.
    private func appearance(in entering: Bool) {
        panel.ignoresMouseEvents = !entering
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduceMotion ? 0 : entering ? 0.16 : 0.12
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = entering ? 1 : 0
            backdrop.animator().alphaValue = entering ? 1 : 0
        }
    }

    func setHovered(_ on: Bool) {
        if resizing, !on { return }  // the pointer runs ahead of the card during a corner drag
        // A drag that started inside keeps control until the button comes up (VideoInputView calls back then).
        if !on, control.isControlling, NSEvent.pressedMouseButtons != 0 { return }
        if !on, tracksPointer, panel.convertToScreen(card.frame).contains(NSEvent.mouseLocation) { return }  // stray exit
        hovered = on
        if chip {
            collapseWork?.cancel(); collapseWork = nil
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
        syncControl(hover: on)
    }

    // MARK: Stepping in

    /// Re-derives whether the app can be controlled now and reports a change of who has it.
    private func syncControl(hover: Bool? = nil) {
        let was = control.isControlling
        control.available = visible && expanded && interactive && onInput != nil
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
                                          userInfo: [.announcement: DeskText.controlling(desk?.app ?? tagTitle),
                                                     .priority: NSAccessibilityPriorityLevel.high.rawValue]) }
        }
        applyControlVisuals(animated: visible)
    }

    /// Opening the chip consumes the click. A separate click can take control of a desk app.
    func videoClicked() {
        guard visible else { return }
        if canExpand {
            expanded = true
            layout(animated: !reduceMotion)
            setHovered(true)
            return
        }
        let was = control.isControlling
        if !hovered { hovered = true }
        control.handle(.click)
        finishControlChange(was)
    }

    /// Esc, leaving the preview or hiding the viewer gives control back.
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
    var videoOnScreen: CGRect { panel.convertToScreen(input.frame) }

    /// Forwards a pointer event over the video (only while controlling), at the global point it shows.
    func videoEvent(_ e: NSEvent, at p: CGPoint) {
        guard control.isControlling, let g = DeskViewMapping.global(p, box: video.bounds, source: windowBounds) else { return }
        onInput?(e, g)
    }

    var controlPhase: DeskControl.Phase { control.phase }

    func applyControlVisuals(animated: Bool) {
        let phase = control.phase
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.15)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        ring.opacity = phase == .controlling ? 1 : 0
        CATransaction.commit()
        controls()
        input.updateCursor()
        showCursor(AgentCursorFeed.shared.state)
    }

    /// Frames shown since the panel was made (the live desk check).
    private(set) var frameCount = 0

    private(set) var lastFrame: IOSurface?

    func showPreview(_ image: CGImage?) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        video.contents = image
        lastFrame = nil
        CATransaction.commit()
    }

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

    /// Resize the actual input window along with the picture. Reserving its final
    /// size up front would block clicks before the expanding video reaches them.
    private func layout(animated: Bool = false) {
        sizeAnimation?.invalidate()
        sizeAnimation = nil
        let v = Self.displaySize(aspect: aspect, size: expanded ? size : min(Self.chipSide, size))
        let target = CGSize(width: max(v.width, PiPLayout.minimum), height: max(v.height, PiPLayout.minimum))
        let start = panel.frame.size
        guard animated, !offscreen, visible, start != target else { layoutCard(target); return }
        let began = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            let t = min(1, (CACurrentMediaTime() - began) / 0.2)
            if t >= 1 { timer.invalidate() }
            MainActor.assumeIsolated {
                guard let self else { return }
                let eased = 1 - pow(1 - t, 3)
                self.layoutCard(CGSize(width: (start.width + (target.width - start.width) * eased).rounded(),
                                       height: (start.height + (target.height - start.height) * eased).rounded()))
                if t >= 1 { self.sizeAnimation = nil }
            }
        }
        sizeAnimation = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func layoutCard(_ dimensions: CGSize) {
        var f = panel.frame
        if dimensions != f.size {
            if corner == .topLeft || corner == .topRight { f.origin.y += f.height - dimensions.height }
            if corner == .bottomRight || corner == .topRight { f.origin.x += f.width - dimensions.width }
            f.size = dimensions
            panel.setFrame(f, display: true)
        }
        backdrop.setFrame(panel.frame.insetBy(dx: -Self.pad, dy: -Self.pad), display: true)
        let cf = CGRect(origin: .zero, size: dimensions)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        card.frame = cf
        shadow.frame = cf.offsetBy(dx: Self.pad, dy: Self.pad)
        shadow.shadowPath = CGPath(roundedRect: cf, cornerWidth: Self.radius, cornerHeight: Self.radius, transform: nil)
        clip.frame = card.bounds
        video.frame = card.bounds
        ring.frame = card.bounds
        for (index, back) in backs.enumerated() {
            back.isHidden = page.titles.count <= index + 1
            let depth = CGFloat(index + 1)
            let up = corner == .bottomLeft || corner == .bottomRight
            back.frame = shadow.frame.insetBy(dx: 6 * depth, dy: 0).offsetBy(dx: 0, dy: (up ? 6 : -6) * depth)
            back.backgroundColor = CGColor(gray: index == 0 ? 0.64 : 0.81, alpha: 0.96)
        }
        fitTag(width: cf.width - 12)
        tag.position = CGPoint(x: 6 + tag.bounds.width / 2, y: 6 + tag.bounds.height / 2)
        tag.opacity = chip && !expanded ? 1 : 0
        CATransaction.commit()
        input.frame = cf
        let s = PiPLayout(size: cf.size, moveWidth: move.labelWidth, centerWidth: center.labelWidth, multiple: page.multiple)
        close.frame = s.close
        move.frame = s.move
        move.showsLabel = s.labelled
        previous.frame = s.previous ?? .zero
        next.frame = s.next ?? .zero
        center.frame = s.center ?? .zero
        center.showsLabel = center.frame.width >= center.labelWidth
        controls()
        for grip in grips {
            let k = ResizeGrip.side, c = grip.corner
            grip.frame = CGRect(x: c.left ? cf.minX : cf.maxX - k, y: c.top ? cf.maxY - k : cf.minY, width: k, height: k)
            grip.isHidden = !expanded
        }
        showCursor(AgentCursorFeed.shared.state)
    }

    private var shortTitle: String {
        tagTitle.components(separatedBy: " · ").first ?? tagTitle
    }

    /// The chip's tag: "<app> · live", else "<app>", else "live", whichever fits the chip whole.
    private func fitTag(width: CGFloat) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: NSColor(white: 1, alpha: 0.9)]
        let labels: [String]
        if page.multiple {
            let count = String(page.titles.count)
            labels = [shortTitle + " · " + count, count + " cards", count]
        } else if windowID == 0 {
            labels = [shortTitle, "Tab", "Tab"]
        } else {
            labels = [shortTitle + " · live", shortTitle, "live"]
        }
        let options = labels.map { NSAttributedString(string: $0, attributes: attrs) }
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
        let vf = screen.visibleFrame, f = panel.frame, m: CGFloat = 16
        let x = corner == .bottomLeft || corner == .topLeft ? vf.minX + m : vf.maxX - f.width - m
        let y = corner == .bottomLeft || corner == .bottomRight ? vf.minY + m : vf.maxY - f.height - m
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        backdrop.setFrameOrigin(CGPoint(x: panel.frame.minX - Self.pad, y: panel.frame.minY - Self.pad))
    }

    /// Offscreen demos render both windows into one image.
    private func snapshotRoot() -> NSView {
        let root = backdrop.contentView!
        panel.contentView = nil
        root.addSubview(contentView)
        contentView.frame = shadow.frame
        return root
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
        for (name, expand) in [("chip", false), ("expanded", true)] {
            let v = ViewerPanel(onClose: {})
            v.offscreen = true
            v.tracksPointer = false
            var config = OverlayConfig()
            config.presence = .menubar
            v.present(title: "TextEdit", window: Windows.Entry(id: 0, pid: 0, bounds: CGRect(x: 0, y: 0, width: 800, height: 520),
                                                                       onScreen: true), config: config)
            v.panel.alphaValue = 0.01
            v.video.contents = fake.cgImage(forProposedRect: nil, context: nil, hints: nil)
            if expand { v.videoClicked() }
            let root = v.snapshotRoot()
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
            Shot(name: "stack", desk: .init(app: "Dictionary", here: false), hovered: true, control: false,
                 size: 360, art: .dictionary),
            Shot(name: "stack-idle", desk: .init(app: "Dictionary", here: false), hovered: false, control: false,
                 size: 360, art: .dictionary),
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
            v.present(title: s.desk?.app ?? "",
                      window: Windows.Entry(id: 1, pid: 0, bounds: CGRect(origin: .zero, size: image.size), onScreen: true),
                      config: config, desk: s.desk, page: s.name.hasPrefix("stack")
                          ? Page(titles: ["Dictionary", "Chrome", "Firefox"], index: 0) : Page())
            v.panel.alphaValue = 0.01
            v.video.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            if s.hovered { v.setHovered(true) }
            if s.control { v.videoClicked() }
            v.applyControlVisuals(animated: false)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            for l in [v.ring, v.card, v.video] { l.removeAllAnimations() }
            CATransaction.commit()
            let root = v.snapshotRoot()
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
    static func viewer() -> NSPanel {
        let panel = KeylessPanel(contentRect: CGRect(x: 0, y: 0, width: 120, height: 120),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        return panel
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Draggable content view that reports hover over the video card.
private final class HoverView: NSView {
    var onAppearance: (() -> Void)?
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearance?()
    }
    var onHover: ((Bool) -> Void)?
    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { nil }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }
}

/// Keep the grip inside the video, clear of the inset controls.
private final class ResizeGrip: NSView {
    enum Corner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
        var left: Bool { self == .topLeft || self == .bottomLeft }
        var top: Bool { self == .topLeft || self == .topRight }
    }
    enum Phase { case began, moved, ended }
    static let side: CGFloat = 9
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

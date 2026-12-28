import AppKit
import CoreGraphics
import Foundation
import TCUProtocol
import TCUOverlay
import Testing
@testable import TCUViewer

@Test func autoShowsOnlyWhenTheAppIsNotVisibleToTheUser() {
    let p = ViewerPolicy()
    #expect(p.shouldShow(hasSession: true, appVisibleToUser: false, canCapture: true))
    #expect(!p.shouldShow(hasSession: true, appVisibleToUser: true, canCapture: true))
    #expect(!p.shouldShow(hasSession: false, appVisibleToUser: false, canCapture: true))
    #expect(!p.shouldShow(hasSession: true, appVisibleToUser: false, canCapture: false))
}

@Test func forcedModesLastForTheTurn() {
    var p = ViewerPolicy()
    p.forced = .hide
    #expect(!p.shouldShow(hasSession: true, appVisibleToUser: false, canCapture: true))
    p.forced = .show
    #expect(p.shouldShow(hasSession: true, appVisibleToUser: true, canCapture: true))
    p.closedForTurn = true                      // close button wins until the next turn
    #expect(!p.shouldShow(hasSession: true, appVisibleToUser: false, canCapture: true))
    p.endTurn()
    #expect(p == ViewerPolicy())
}

@Test func configViewerOff() {
    var p = ViewerPolicy()
    p.configMode = .never
    #expect(!p.shouldShow(hasSession: true, appVisibleToUser: false, canCapture: true))
    p.forced = .show                            // an explicit request still shows it
    #expect(p.shouldShow(hasSession: true, appVisibleToUser: false, canCapture: true))
}

@Test func registersViewerAndAudioRequests() {
    let router = RequestRouter()
    TCUViewerModule.register(into: router)
    #expect(Set(router.registeredTypeNames) == [TCUBrowserPreviewRequest.typeName, TCUViewerRequest.typeName, ComputerUseIPCStartAudioRecordingRequest.typeName,
                                               ComputerUseIPCStopAudioRecordingRequest.typeName])
}

@Test func stopWithoutStartFails() async {
    await #expect(throws: ServiceError.self) { _ = try await AudioRecorder().stop() }
}

/// Live: needs Screen Recording for the process running the tests (skipped otherwise).
@Test(.enabled(if: CGPreflightScreenCaptureAccess(), "needs Screen Recording permission"))
func threeSecondRecordingIsAValidWav() async throws {
    let r = AudioRecorder()
    try await r.start(maxDurationMilliseconds: 10_000)
    try await Task.sleep(for: .seconds(3))
    let url = try await r.stop()
    let d = try Data(contentsOf: url)
    defer { try? FileManager.default.removeItem(at: url) }
    func u32(_ o: Int) -> UInt32 { d[o..<o + 4].enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * $1.offset) } }
    func u16(_ o: Int) -> UInt16 { UInt16(d[o]) | UInt16(d[o + 1]) << 8 }
    #expect(String(decoding: d[0..<4], as: UTF8.self) == "RIFF")
    #expect(String(decoding: d[8..<12], as: UTF8.self) == "WAVE")
    // Find the fmt and data chunks.
    var o = 12, fmt = -1, dataLen = -1
    while o + 8 <= d.count {
        let id = String(decoding: d[o..<o + 4], as: UTF8.self), len = Int(u32(o + 4))
        if id == "fmt " { fmt = o + 8 }
        if id == "data" { dataLen = len; break }
        o += 8 + len + (len & 1)
    }
    #expect(fmt > 0)
    #expect(u16(fmt) == 1)                  // PCM
    #expect(u16(fmt + 2) == 2)              // stereo
    #expect(u32(fmt + 4) == 24_000)         // 24 kHz
    #expect(u16(fmt + 14) == 16)            // 16-bit
    let seconds = Double(dataLen) / (24_000 * 4)
    #expect(seconds > 2.5 && seconds < 3.6, "recorded \(seconds) s")
}

@MainActor private func previewEvent(_ type: NSEvent.EventType, at point: CGPoint, window: Int) throws -> NSEvent {
    try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                   windowNumber: window, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
}

/// Dispatch directly to the preview without posting events to the desktop.
@MainActor private func clickPreview(_ viewer: ViewerPanel) throws {
    let input = viewer.probe.input
    let root = try #require(input.superview)
    let point = CGPoint(x: input.frame.midX, y: input.frame.midY)
    let hit = try #require(root.hitTest(point))
    try #require(hit === input)
    let location = root.convert(point, to: nil)
    hit.mouseDown(with: try previewEvent(.leftMouseDown, at: location, window: viewer.probe.windowNumber))
    hit.mouseUp(with: try previewEvent(.leftMouseUp, at: location, window: viewer.probe.windowNumber))
}

@Test @MainActor func draggingMiniPreviewDoesNotExpandIt() throws {
    _ = NSApplication.shared
    let viewer = ViewerPanel(onClose: {})
    viewer.offscreen = true
    viewer.tracksPointer = false
    var config = OverlayConfig()
    config.presence = .menubar
    let window = Windows.Entry(id: 7, pid: 42, bounds: CGRect(x: 0, y: 0, width: 900, height: 600), onScreen: true)
    viewer.present(title: "Preview", window: window, config: config, desk: .init(app: "Preview", here: true))
    viewer.setHovered(true)
    // A detached input view exercises drag recognition without starting a system window drag.
    let input = VideoInputView(frame: viewer.probe.input.bounds)
    input.panel = viewer
    let start = CGPoint(x: 20, y: 20)
    input.mouseDown(with: try previewEvent(.leftMouseDown, at: start, window: 0))
    input.mouseDragged(with: try previewEvent(.leftMouseDragged, at: CGPoint(x: 40, y: 20), window: 0))
    input.mouseUp(with: try previewEvent(.leftMouseUp, at: start, window: 0))
    #expect(!viewer.expanded)
    try clickPreview(viewer)
    #expect(viewer.expanded && !viewer.canControl)
}

@Test @MainActor func openingMiniPreviewDoesNotTakeControl() throws {
    _ = NSApplication.shared
    let viewer = ViewerPanel(onClose: {})
    viewer.offscreen = true
    viewer.tracksPointer = false
    viewer.onInput = { _, _ in Issue.record("Opening or taking control forwarded a click") }
    var config = OverlayConfig()
    config.presence = .menubar
    let window = Windows.Entry(id: 7, pid: 42, bounds: CGRect(x: 0, y: 0, width: 900, height: 600), onScreen: true)
    viewer.present(title: "Preview", window: window, config: config, desk: .init(app: "Preview", here: false))
    // The chip can appear under the pointer without any mouseEntered event.
    try clickPreview(viewer)
    #expect(viewer.expanded && viewer.controlPhase == .hint)
    #expect(!viewer.isControlling)
    try clickPreview(viewer)
    #expect(viewer.isControlling)
    viewer.releaseControl()
}

@Test @MainActor func viewerWindowOnlyInterceptsTheVisibleCard() throws {
    _ = NSApplication.shared
    let viewer = ViewerPanel(onClose: {})
    viewer.offscreen = true
    viewer.tracksPointer = false
    var config = OverlayConfig()
    config.viewer.size = 551
    let window = Windows.Entry(id: 7, pid: 42, bounds: CGRect(x: 0, y: 0, width: 900, height: 600), onScreen: true)
    for corner in OverlayConfig.Corner.allCases {
        config.viewer.corner = corner
        config.presence = .menubar
        viewer.present(title: "Preview", window: window, config: config,
                       page: .init(titles: ["Preview", "Chrome", "Firefox"], index: 0))
        let panel = try #require(viewer.probe.input.window)
        let chip = viewer.cardOnScreen
        #expect(chip.width == 120)
        #expect(panel.frame == chip)
        #expect(!panel.isMovableByWindowBackground)
        #expect(viewer.backdrop.ignoresMouseEvents)
        #expect(!panel.frame.contains(CGPoint(x: chip.minX - 100, y: chip.midY)))
        #expect(!panel.frame.contains(CGPoint(x: chip.midX, y: chip.minY - 1)))
        viewer.setHovered(true)
        #expect(!viewer.expanded)
        #expect(panel.frame == chip)
        try clickPreview(viewer)
        #expect(viewer.cardOnScreen.width == 551)
        #expect(panel.frame == viewer.cardOnScreen)
        #expect(viewer.probe.input.superview?.subviews.allSatisfy {
            $0.isHidden || viewer.probe.card.contains($0.frame)
        } == true)
        let right = corner == .topRight || corner == .bottomRight
        let top = corner == .topLeft || corner == .topRight
        #expect(right ? panel.frame.maxX == chip.maxX : panel.frame.minX == chip.minX)
        #expect(top ? panel.frame.maxY == chip.maxY : panel.frame.minY == chip.minY)
        #expect(viewer.backdrop.frame == panel.frame.insetBy(dx: -ViewerPanel.pad, dy: -ViewerPanel.pad))
        config.presence = .banner
        viewer.present(title: "Preview", window: window, config: config)
        #expect(viewer.expanded)
        #expect(panel.frame == viewer.cardOnScreen)
    }
}

/// Opt-in: briefly shows a nonactivating preview. Query WindowServer without moving the user's pointer.
@Test @MainActor func liveViewerClickThrough() async throws {
    guard ProcessInfo.processInfo.environment["TCU_VIEWER_LIVE_TEST"] == "1" else { return }
    _ = NSApplication.shared
    let viewer = ViewerPanel(onClose: {})
    viewer.tracksPointer = false
    let screen = try #require(NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) })
    var config = OverlayConfig()
    config.presence = .menubar
    config.viewer.size = 260
    config.viewer.corner = NSEvent.mouseLocation.x >= screen.visibleFrame.midX ? .bottomLeft : .bottomRight
    let window = Windows.Entry(id: 7, pid: 42, bounds: CGRect(x: 0, y: 0, width: 900, height: 600), onScreen: true)
    viewer.present(title: "Preview", window: window, config: config, page: .init(titles: ["Preview", "Chrome"], index: 0))
    defer { viewer.dismiss() }
    let panel = try #require(viewer.probe.input.window)
    try await Task.sleep(for: .milliseconds(220))
    #expect(panel.isVisible && viewer.backdrop.isVisible)
    let chip = panel.frame
    func target(_ y: CGFloat) -> Int {
        NSWindow.windowNumber(at: CGPoint(x: chip.midX, y: y), belowWindowWithWindowNumber: 0)
    }
    let viewerWindows = [panel.windowNumber, viewer.backdrop.windowNumber]
    #expect(target(chip.midY) == panel.windowNumber)
    #expect(!viewerWindows.contains(target(chip.minY - 4))) // shadow
    #expect(!viewerWindows.contains(target(chip.maxY + 3))) // stacked edge
    let outside = chip.maxY + 50
    #expect(!viewerWindows.contains(target(outside)))
    viewer.setHovered(true)
    try await Task.sleep(for: .milliseconds(280))
    #expect(panel.frame == chip)
    #expect(!viewerWindows.contains(target(outside)))
    try clickPreview(viewer)
    try await Task.sleep(for: .milliseconds(280))
    #expect(target(outside) == panel.windowNumber)
    viewer.setHovered(false)
    try await Task.sleep(for: .milliseconds(900))
    #expect(panel.frame == chip)
    #expect(!viewerWindows.contains(target(outside)))
}

// MARK: Desk viewer

@Test func deskShowsOneWindowTightAndSeveralTogether() {
    let desk = CGRect(x: 3000, y: 1200, width: 1440, height: 900)
    let calc = DeskViewContent.Window(id: 7, bounds: CGRect(x: 3600, y: 1400, width: 232, height: 408))
    #expect(DeskViewContent.choose(focus: 7, windows: [], desk: desk) == nil)
    // One window: that window, exactly (what the viewer shows for any app).
    #expect(DeskViewContent.choose(focus: 7, windows: [calc], desk: desk) == .window(7, calc.bounds))
    // Two: their union plus the margins (more above, for the strip), never above the desk's menu bar band or outside
    // the desk.
    let dict = DeskViewContent.Window(id: 9, bounds: CGRect(x: 3300, y: 1400, width: 560, height: 380))
    guard case .desk(let r) = DeskViewContent.choose(focus: 7, windows: [calc, dict], desk: desk) else {
        Issue.record("expected the whole desk"); return
    }
    #expect(r == CGRect(x: 3300 - 16, y: 1400 - 48, width: 3860 + 16 - 3284, height: 1808 + 16 - 1352))
    #expect(DeskViewContent.choose(focus: 9, windows: [calc, dict], desk: desk)?.source == r)
    let high = DeskViewContent.Window(id: 10, bounds: CGRect(x: 3010, y: 1210, width: 560, height: 380))
    let clamped = DeskViewContent.choose(focus: 7, windows: [calc, high], desk: desk)!.source
    #expect(clamped.minX == 3000 && clamped.minY == 1200 + DeskViewContent.menuBar && desk.contains(clamped))
}

@Test func videoPointsMapToTheDeskAndBack() {
    let source = CGRect(x: 3600, y: 1400, width: 232, height: 408)
    let box = CGRect(x: 0, y: 0, width: 182, height: 320)   // the card for a 320 viewer
    // Top-left of the video (y up) is the window's top-left; bottom-right its bottom-right.
    let tl = DeskViewMapping.global(CGPoint(x: 0.5, y: 319.5), box: box, source: source)!
    #expect(abs(tl.x - 3600) < 1 && abs(tl.y - 1400) < 1)
    let br = DeskViewMapping.global(CGPoint(x: 181.5, y: 0.5), box: box, source: source)!
    #expect(abs(br.x - 3832) < 1 && abs(br.y - 1808) < 1)
    // A button in the middle survives the round trip.
    let g = CGPoint(x: 3700, y: 1700)
    let v = DeskViewMapping.video(g, box: box, source: source)
    let back = DeskViewMapping.global(v, box: box, source: source)!
    #expect(abs(back.x - g.x) < 0.001 && abs(back.y - g.y) < 0.001)
    // Letterbox (a box wider than the picture): outside the picture maps to nothing.
    let wide = CGRect(x: 0, y: 0, width: 400, height: 320)
    #expect(DeskViewMapping.global(CGPoint(x: 10, y: 160), box: wide, source: source) == nil)
    #expect(DeskViewMapping.global(CGPoint(x: 200, y: 160), box: wide, source: source) != nil)
}

@Test func clicksGoToTheFrontmostDeskWindowMenusFirst() {
    let p = CGPoint(x: 3700, y: 1500)
    let windows = [
        DeskViewMapping.Hit(id: 1, pid: 99, layer: 25, bounds: CGRect(x: 0, y: 0, width: 9999, height: 9999)),   // system
        DeskViewMapping.Hit(id: 2, pid: 50, layer: 0, bounds: CGRect(x: 3650, y: 1450, width: 100, height: 100)), // someone else
        DeskViewMapping.Hit(id: 3, pid: 42, layer: 101, bounds: CGRect(x: 3680, y: 1480, width: 120, height: 90)), // its menu
        DeskViewMapping.Hit(id: 4, pid: 42, layer: 0, bounds: CGRect(x: 3600, y: 1400, width: 232, height: 408)),
    ]
    #expect(DeskViewMapping.target(at: p, windows: windows, pids: [42])?.id == 3)
    #expect(DeskViewMapping.target(at: CGPoint(x: 3610, y: 1410), windows: windows, pids: [42])?.id == 4)
    #expect(DeskViewMapping.target(at: CGPoint(x: 10, y: 10), windows: windows, pids: [42]) == nil)
}

@Test func controlNeedsAClickAndEscOrLeavingGivesItBack() {
    var c = DeskControl()
    // Not on a desk (or brought here): nothing happens.
    #expect(c.handle(.hover(true)) == .pass && c.phase == .off)
    #expect(c.handle(.click) == .pass && !c.isControlling)
    c.available = true
    #expect(c.handle(.hover(true)) == .pass && c.phase == .hint)
    // The first click takes control and is not forwarded; later clicks are.
    #expect(c.handle(.click) == .swallow && c.isControlling)
    #expect(c.handle(.click) == .forward)
    // Esc gives it back (swallowed: not the app's, not a stop); the hint stays while hovered.
    #expect(c.handle(.escape) == .swallow && c.phase == .hint)
    #expect(c.handle(.escape) == .pass)          // a later Esc is the user's (stops agents as usual)
    _ = c.handle(.click)
    #expect(c.handle(.hover(false)) == .pass && c.phase == .off)  // leaving the video
    _ = c.handle(.hover(true)); _ = c.handle(.click)
    c.available = false                          // brought here, hidden, collapsed
    #expect(c.phase == .off && !c.available)
}

@Test func compactControlsNeverOverlap() {
    for width in [PiPLayout.minimum, 90, 120, 182, 320] {
        let size = CGSize(width: width, height: 90)
        let layout = PiPLayout(size: size, moveWidth: 112, centerWidth: 180, multiple: true)
        var seen = [CGRect]()
        for frame in [layout.close, layout.move, layout.center, layout.previous, layout.next].compactMap({ $0 }) {
            #expect(CGRect(origin: .zero, size: size).contains(frame))
            #expect(!seen.contains { $0.intersects(frame) })
            seen.append(frame)
        }
    }
}

@Test func deckTracksOwnersAndKeepsManualSelection() {
    var deck = ViewerDeck()
    let a = AppRef(pid: 10, bundleIdentifier: "A", windowID: 1, session: "a")
    let b = AppRef(pid: 20, bundleIdentifier: "B", session: "b")
    let tab = UUID()
    deck.update(a)
    deck.update(b)
    deck.update(tab: tab, session: "a")
    deck.update(AppRef(pid: 10, bundleIdentifier: "A", session: "b"))
    let ids = deck.cards.map(\.id)
    #expect(ids == [.app(10), .app(20), .tab(tab)])
    #expect(deck.cards.first?.app?.windowID == 1)
    #expect(deck.selection(in: ids, holding: nil) == .app(10))
    deck.select(.app(20))
    deck.update(a)
    #expect(deck.selection(in: ids, holding: nil) == .app(20))
    #expect(deck.selection(in: ids, holding: .tab(tab)) == .tab(tab))
    deck.dismiss(.app(20))
    #expect(deck.hidden.contains(.app(20)))
    deck.end(session: "a")
    #expect(deck.cards.map(\.id) == [.app(10), .app(20)])
    deck.end(session: "b", app: 20)
    #expect(deck.hidden.isEmpty)
    #expect(deck.cards.map(\.id) == [.app(10)])
    deck.end(session: "b")
    #expect(deck.cards.isEmpty)
}

@Test func keysWhileControllingGoToTheAppEscReleases() {
    #expect(KeyCapture.route(type: .keyDown, keyCode: 53, flags: []) == .release)
    #expect(KeyCapture.route(type: .keyUp, keyCode: 53, flags: []) == .release)
    #expect(KeyCapture.route(type: .keyDown, keyCode: 53, flags: .maskShift) == .forward)  // ⇧Esc is the app's
    #expect(KeyCapture.route(type: .keyDown, keyCode: 0, flags: []) == .forward)
    #expect(KeyCapture.route(type: .keyDown, keyCode: 13, flags: .maskCommand) == .forward)  // ⌘W: the desk app's
    #expect(KeyCapture.route(type: .keyDown, keyCode: 48, flags: .maskCommand) == .releaseAndPass)  // ⌘Tab
    #expect(KeyCapture.route(type: .keyDown, keyCode: 49, flags: .maskCommand) == .releaseAndPass)  // ⌘Space
    #expect(KeyCapture.route(type: .flagsChanged, keyCode: 55, flags: .maskCommand) == .pass)
}

@Test func aClickTakesControlEvenWhenNoHoverWasSeen() {
    // The card appeared under a resting pointer: no hover-enter ever came. The first click still takes control.
    var c = DeskControl(available: true)
    #expect(c.phase == .off)
    #expect(c.handle(.click) == .swallow && c.isControlling)
}

@Test @MainActor func viewerShowsBringHereOnHoverAndLeavesTheVideoClickable() throws {
    _ = NSApplication.shared
    let panel = ViewerPanel(onClose: {})
    panel.tracksPointer = false
    panel.offscreen = true
    var moves = 0
    panel.onMove = { moves += 1 }
    panel.onInput = { _, _ in }
    var config = OverlayConfig()
    config.presence = .banner
    let window = Windows.Entry(id: 7, pid: 42, bounds: CGRect(x: 0, y: 0, width: 900, height: 600), onScreen: true)
    for desk: ViewerPanel.DeskChrome? in [nil, .init(app: "Chrome", here: false, interactive: false),
                                         .init(app: "Chrome", here: false), .init(app: "Chrome", here: true)] {
        panel.present(title: "Chrome", window: window, config: config, desk: desk)
        let input = panel.probe.input
        let root = try #require(input.superview)
        let label = desk?.here == true ? DeskText.sendBackShort : DeskText.bringHereShort
        let button = try #require(root.subviews.compactMap { $0 as? StripButton }.first { $0.accessibilityLabel() == label })
        panel.setHovered(false)
        #expect(button.isHidden)
        panel.setHovered(true)
        #expect(!button.isHidden && button.alphaValue == 1 && button.showsLabel)
        #expect(input.frame.contains(button.frame))
        #expect(root.hitTest(CGPoint(x: button.frame.midX, y: button.frame.midY)) === button)
        #expect(button.accessibilityPerformPress())
        let interactive = desk?.here == false && desk?.interactive == true
        #expect(panel.canControl == interactive)
        if interactive {
            panel.videoClicked()
            #expect(button.isHidden)
            #expect(root.hitTest(CGPoint(x: input.frame.midX, y: input.frame.maxY - 2)) === input)
            panel.releaseControl()
        }
    }
    #expect(moves == 4)
}

@Test @MainActor func pagingWrapsAndDoesNotForwardClicksToBrowserCards() throws {
    _ = NSApplication.shared
    let panel = ViewerPanel(onClose: {})
    panel.offscreen = true
    panel.tracksPointer = false
    panel.onInput = { _, _ in Issue.record("Unexpected input to browser card") }
    var selections: [Int] = []
    panel.onSelect = { selections.append($0) }
    var config = OverlayConfig()
    config.presence = .banner
    let window = Windows.Entry(id: 0, pid: 0, bounds: CGRect(x: 0, y: 0, width: 1100, height: 730), onScreen: false)
    let titles = ["Firefox · A long title for a browser tab", "Chrome", "Dictionary"]
    panel.present(title: titles[0], window: window, config: config, page: .init(titles: titles, index: 0))
    panel.setHovered(true)
    let root = try #require(panel.probe.input.superview)
    let buttons = root.subviews.compactMap { $0 as? StripButton }
    for label in ["Previous preview", "Next preview"] {
        let button = try #require(buttons.first { $0.accessibilityLabel() == label })
        #expect(!button.isHidden)
        #expect(button.accessibilityPerformPress())
    }
    #expect(selections == [2, 1])
    #expect(buttons.contains { $0.showsLabel && $0.accessibilityLabel() == "Firefox  1/3" })
    panel.videoClicked()
    #expect(!panel.isControlling)
}

/// Offscreen snapshots of the desk viewer (`desk-*.png`), only with `TCU_UI_DEMO_OUT` set. Nothing is put on screen.
@Test @MainActor func deskViewerSnapshots() {
    guard let dir = ProcessInfo.processInfo.environment["TCU_UI_DEMO_OUT"] else { return }
    _ = NSApplication.shared
    TCUViewerModule.deskDemo(out: URL(fileURLWithPath: dir))
}

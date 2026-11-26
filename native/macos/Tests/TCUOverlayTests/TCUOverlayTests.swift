import CoreGraphics
import Foundation
import Testing
@testable import TCUOverlay
import TCUProtocol

@Test func configDefaultsWhenMissingOrMalformed() {
    #expect(OverlayConfig.parse(Data("{}".utf8)) == OverlayConfig())
    #expect(OverlayConfig.parse(Data("not json".utf8)) == OverlayConfig())
    #expect(OverlayConfig.load(from: URL(fileURLWithPath: "/nonexistent/tcu.json")) == OverlayConfig())
    let c = OverlayConfig()
    #expect(c.usingComputer == "Your agent is using your Mac" && c.escToCancel == "esc to stop")
    #expect(c.accentColor == RGBA(hex: "#5b2dd6"))
}

@Test func configParsesOverlayKey() {
    let json = #"""
    {"viewer":"off","overlay":{"accentColor":"#ff8800","direction":"rtl","locale":"fr",
     "strings":{"usingComputer":"Votre agent utilise votre ordinateur","escToCancel":"Échap pour annuler"}}}
    """#
    let c = OverlayConfig.parse(Data(json.utf8))
    #expect(c.accentColor == RGBA(r: 1, g: 0x88 / 255.0, b: 0))
    #expect(c.rightToLeft)
    #expect(c.locale == "fr")
    #expect(c.usingComputer == "Votre agent utilise votre ordinateur" && c.escToCancel == "Échap pour annuler")
    // Partial strings and a bad color keep the defaults.
    let p = OverlayConfig.parse(Data(#"{"overlay":{"accentColor":"blue","strings":{"escToCancel":"Esc stops"}}}"#.utf8))
    #expect(p.accentColor == OverlayConfig().accentColor)
    #expect(p.usingComputer == OverlayConfig().usingComputer && p.escToCancel == "Esc stops")
}

@Test func hexColors() {
    #expect(RGBA(hex: "#fff") == RGBA(r: 1, g: 1, b: 1))
    #expect(RGBA(hex: "00000080")?.a == Double(0x80) / 255)
    #expect(RGBA(hex: "#12345") == nil)
}

@Test func configParsesLookAndFeelLeniently() {
    let json = #"""
    {"overlay":{"cursor":{"style":"arrow","scale":9,"fill":"accent","outline":"#000","fog":false,"fogOpacity":"x"},
     "motion":{"speed":2,"rotate":false,"maxWaitMs":-5},"click":{"ripple":true,"rippleColor":"#00ff00","pressScale":0.1},
     "banner":{"enabled":false,"position":"bottom"},"viewer":{"mode":"always","size":5000,"corner":"topLeft","showCursor":0}}}
    """#
    let c = OverlayConfig.parse(Data(json.utf8))
    #expect(c.cursor.style == .arrow && c.cursor.scale == 3 && c.cursor.fill == .accent && !c.cursor.fog)
    #expect(c.cursor.outline == RGBA(r: 0, g: 0, b: 0) && c.cursor.fogOpacity == 0.3)   // bad type keeps default
    #expect(c.motion.speed == 2 && !c.motion.rotate && c.motion.maxWaitMs == 0)
    #expect(c.click.ripple && c.click.rippleColor == .color(RGBA(r: 0, g: 1, b: 0)) && c.click.pressScale == 0.4)
    #expect(!c.banner.enabled && c.banner.position == .bottom)
    #expect(c.viewer.mode == .always && c.viewer.size == 1000 && c.viewer.corner == .topLeft)
    #expect(c.viewer.showCursor)                    // 0 is not a JSON boolean
    #expect(OverlayConfig.parse(Data(#"{"viewer":"off"}"#.utf8)).viewer.mode == .never)  // legacy key
    // banner.appearance: case-insensitive; unknown values keep `auto`.
    #expect(c.banner.appearance == .auto)
    let dark = #"{"overlay":{"banner":{"appearance":"Dark"}}}"#, junk = #"{"overlay":{"banner":{"appearance":"dim"}}}"#
    #expect(OverlayConfig.parse(Data(dark.utf8)).banner.appearance == .dark)
    #expect(OverlayConfig.parse(Data(junk.utf8)).banner.appearance == .auto)
    // Defaults: the two-pointer mark, fog and motion.
    let d = OverlayConfig()
    #expect(d.cursor.style == .two && d.cursor.fogRadius == 21 && d.click.pressScale == 0.7 && d.motion.damping == 0.9)
}

@Test func configReloadsWhenTheFileChanges() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-overlay-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(#"{"overlay":{"cursor":{"scale":2}}}"#.utf8).write(to: url)
    #expect(OverlayConfig.current(url: url).cursor.scale == 2)
    try Data(#"{"overlay":{"cursor":{"scale":1.5}}}"#.utf8).write(to: url)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: url.path)
    #expect(OverlayConfig.current(url: url).cursor.scale == 1.5)
}

@Test func springStartsAtZeroAndSettlesAtOne() {
    let s = Spring(response: 0.35, dampingFraction: 0.8)
    #expect(s.value(at: 0) == 0)
    #expect(abs(s.velocity(at: 0.0001)) < 1)          // starts at rest
    #expect(abs(s.value(at: 2) - 1) < 1e-6)
    // Underdamped: a small overshoot (ζ = 0.8 → e^(-πζ/√(1-ζ²)) ≈ 1.5 %).
    let peak = stride(from: 0.0, to: 1, by: 0.001).map(s.value).max()!
    #expect(peak > 1.01 && peak < 1.02)
    #expect(s.settleTime() > 0.3 && s.settleTime() < 0.6)
    #expect(Spring().dampingFraction == 0.9)
}

@Test func springMatchesNumericIntegration() {
    // x'' = -k(x-1) - c x', k = ω², c = 2ζω, integrated with small steps.
    let s = Spring(response: 0.35, dampingFraction: 0.8, initialVelocity: 3)
    let w = 2 * Double.pi / 0.35, k = w * w, c = 2 * 0.8 * w
    var x = 0.0, v = 3.0, t = 0.0
    let dt = 1e-5
    while t < 0.2 { let a = -k * (x - 1) - c * v; v += a * dt; x += v * dt; t += dt }
    #expect(abs(x - s.value(at: 0.2)) < 1e-3)
    let crit = Spring(response: 0.35, dampingFraction: 1)
    #expect(abs(crit.value(at: 2) - 1) < 1e-6)
    #expect(stride(from: 0.0, to: 2, by: 0.01).allSatisfy { crit.value(at: $0) <= 1 + 1e-9 })  // no overshoot
}

@Test func bezierArcEndpointsAndBow() {
    let a = CGPoint(x: 100, y: 400), b = CGPoint(x: 500, y: 400)
    let path = Bezier.arc(from: a, to: b)
    #expect(path.point(at: 0) == a)
    #expect(path.point(at: 1) == b)
    #expect(path.point(at: 0.5).y < 400 - 40)         // bows upward on screen (arc 0.28 of 400 pt)
    #expect(Bezier.arc(from: a, to: b, arc: 0).point(at: 0.5).y == 400)
    // Near the top of the screen it bows the other way instead of leaving it.
    let top = Bezier.arc(from: CGPoint(x: 100, y: 30), to: CGPoint(x: 700, y: 30), bounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
    #expect(top.point(at: 0.5).y > 30)
    // Overshoot continues along the end tangent instead of snapping back.
    #expect(path.point(at: 1.02).x > b.x)
    // Retarget: the first handle follows the current velocity.
    let r = Bezier.arc(from: a, to: b, velocity: CGVector(dx: 0, dy: 900))
    #expect(r.p1.y > a.y && abs(r.p1.x - a.x) < 0.001)
    // Short moves are straight.
    #expect(Bezier.arc(from: a, to: CGPoint(x: 105, y: 400)).point(at: 0.5).y == 400)
}

@Test func glideResponseScalesWithDistanceAndArrivesCloseEnough() {
    #expect(Glide.response(distance: 100) < Glide.response(distance: 1000))
    #expect(Glide.response(distance: 0) >= 0.12 && Glide.response(distance: 1e9) <= 2.2)
    #expect(Glide.response(distance: 400, speed: 2) < Glide.response(distance: 400))
    let g = Glide(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 800, y: 300), now: 10)
    #expect(g.position(at: 10) == CGPoint(x: 0, y: 0))
    #expect(!g.arrived(at: 10.1))
    #expect(g.arrived(at: 10.8))                      // within the 600 ms default wait plus margin
    #expect(g.finished(at: 13))
}

@Test func poseTurnsTowardTravelAndStretches() {
    #expect(CursorPose.forVelocity(.zero).rotation == 0)
    #expect(CursorPose.forVelocity(.zero).stretch == 1)
    // Moving up-left (the arrow's rest heading): no turn.
    #expect(abs(CursorPose.forVelocity(CGVector(dx: -900, dy: -900)).rotation) < 1e-9)
    // Moving right: clockwise, clamped to 76°.
    let right = CursorPose.forVelocity(CGVector(dx: 3000, dy: 0))
    #expect(abs(right.rotation - CursorPose.maxRotation) < 1e-9)
    #expect(right.stretch > 1.3 && right.squash < 0.85)
    #expect(CursorPose.forVelocity(CGVector(dx: 3000, dy: 0), rotate: false, stretch: false) == CursorPose(rotation: 0, stretch: 1, squash: 1, direction: 0))
    // Stretch is along the motion.
    let t = CursorPose(rotation: 0, stretch: 1.2, squash: 0.9, direction: 0).transform
    #expect(abs(CGPoint(x: 1, y: 0).applying(t).x - 1.2) < 1e-6)
    #expect(abs(CGPoint(x: 0, y: 1).applying(t).y - 0.9) < 1e-6)
    #expect(CursorPose.rest.transform.isIdentity)
}

@Test func pressCurveDipsAndReturns() {
    let (one, d1) = CursorLayer.pressCurve(count: 1, scale: 0.7)
    #expect(one.first == 1 && abs(one.last! - 1) < 0.01)
    #expect(one.min()! < 0.85 && one.min()! > 0.69)
    let (two, d2) = CursorLayer.pressCurve(count: 2, scale: 0.7)
    #expect(d2 > d1)
    // Two separate dips.
    let dips = zip(two.dropFirst(), zip(two, two.dropFirst(2))).filter { $0.0 < $0.1.0 && $0.0 <= $0.1.1 }.count
    #expect(dips == 2)
}

@Test func artwork() {
    let classic = Artwork.cursorPath(.classic).boundingBox
    #expect(classic.width > 16 && classic.width < 19 && classic.minX < -3 && classic.minX > -5)  // 18 pt box, tip up-left of the hotspot
    #expect(Artwork.cursorPath(.arrow).boundingBox.minX >= -0.01)
    let fog = Artwork.fog(radius: 21, opacity: 0.3, scale: 2)
    #expect(fog?.width == 168)
    #expect(Artwork.fog(radius: 21, opacity: 0, scale: 2) == nil)
    let frames = Artwork.lensFrames(color: OverlayConfig().accentColor, scale: 1)
    #expect(frames.count == 45)
    let last = Artwork.lensRings(1)
    #expect(last.dot == 0 && last.rings.allSatisfy { $0.a < 0.01 })
}

// MARK: Settings write path

@Test func configWriteRoundTripKeepsUnknownKeysAndOnlyStoresChanges() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-write-\(UUID())/config.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(#"""
    {"computerUse":{"deniedApps":["com.x"]},"viewer":"off","ui":{"stopToast":false},
     "overlay":{"future":1,"cursor":{"scale":2,"future":"keep"},"motion":"garbage"}}
    """#.utf8).write(to: url)

    var c = OverlayConfig.load(from: url)
    #expect(c.cursor.scale == 2 && c.viewer.mode == .never)
    c.cursor.style = .dot
    c.cursor.scale = 1                       // back to default → removed
    c.motion.arc = 0.1 + 0.2                  // 0.30000000000000004 → written as 0.3
    c.cursor.fill = .color(RGBA(hex: "#11223380")!)
    c.accentColor = RGBA(hex: "#5B2DD6")!     // same as the default → not written
    var root = try ConfigFile.read(url)
    c.store(in: &root)
    try ConfigFile.write(root, to: url)

    let back = try ConfigFile.read(url)
    #expect((back["computerUse"] as? [String: Any])?["deniedApps"] as? [String] == ["com.x"])
    #expect((back["ui"] as? [String: Any])?["stopToast"] as? Bool == false)
    #expect(back["viewer"] == nil)                                  // legacy key folded into overlay.viewer.mode
    let o = back["overlay"] as! [String: Any]
    #expect(o["future"] as? Int == 1)
    let cursor = o["cursor"] as! [String: Any]
    #expect(cursor["future"] as? String == "keep" && cursor["scale"] == nil)
    #expect(cursor["style"] as? String == "dot" && cursor["fill"] as? String == "#11223380")
    #expect((o["motion"] as? [String: Any])?["arc"] as? Double == 0.3)
    #expect(o["accentColor"] == nil)
    #expect((o["viewer"] as? [String: Any])?["mode"] as? String == "never")
    #expect(Set(o.keys) == ["future", "cursor", "motion", "viewer"])
    #expect(OverlayConfig.load(from: url) == { var e = c; e.motion.arc = 0.3; return e }())

    // Everything back to defaults leaves only the unknown keys.
    root = try ConfigFile.read(url)
    OverlayConfig().store(in: &root)
    #expect(NSDictionary(dictionary: root["overlay"] as! [String: Any]).isEqual(to: ["future": 1, "cursor": ["future": "keep"]]))
}

@Test func configWriteRefusesToClobberAnUnreadableFile() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-bad-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data("{ oops".utf8).write(to: url)
    #expect(throws: ConfigFile.Unreadable.self) { try ConfigFile.read(url) }
    #expect(try ConfigFile.read(url.appendingPathExtension("missing")).isEmpty)
}

@Test func storedValuesAreClampedOnTheWayBack() throws {
    // A writer that stores an out-of-range value still yields a clamped config.
    var root: [String: Any] = [:]
    ConfigFile.set(&root, ["overlay", "cursor", "scale"], 99)
    ConfigFile.set(&root, ["overlay", "viewer", "size"], 10)
    let c = OverlayConfig.parse(try JSONSerialization.data(withJSONObject: root))
    #expect(c.cursor.scale == 3 && c.viewer.size == 120)
    ConfigFile.set(&root, ["overlay", "cursor", "scale"], nil)
    ConfigFile.set(&root, ["overlay", "viewer", "size"], nil)
    #expect(root.isEmpty)                                          // empty objects are pruned
}

@Test func rgbaHexRoundTrip() {
    #expect(RGBA(hex: "#339cff")!.hex == "#339cff")
    #expect(RGBA(hex: "#ffffffcc")!.hex == "#ffffffcc")
    #expect(RGBA(RGBA(hex: "#ff8800")!.cgColor)?.hex == "#ff8800")
}

// MARK: Two-pointer cursor

@Test func trailConfigDefaultsParsingAndClamping() {
    let d = OverlayConfig().cursor
    #expect(d.style == .two && d.trail == .state && d.gap == 1.5 && d.outlineWidth == 1.5)
    #expect(d.trailColors.acting == RGBA(hex: "#0a0a0a") && d.trailColors.observing == RGBA(hex: "#9dff3a"))
    #expect(d.trailColors.waiting == RGBA(hex: "#ffb000") && d.trailColors.error == RGBA(hex: "#ff2a1f"))
    let json = #"""
    {"overlay":{"cursor":{"style":"two","trail":"session","gap":9,
     "trailColors":{"acting":"#123456","observing":"lime","waiting":7,"error":"#f00","future":"#fff"}}}}
    """#
    let c = OverlayConfig.parse(Data(json.utf8)).cursor
    #expect(c.trail == .session && c.gap == 3)                                  // clamped
    #expect(c.trailColors.acting == RGBA(hex: "#123456") && c.trailColors.error == RGBA(hex: "#ff0000"))
    #expect(c.trailColors.observing == d.trailColors.observing && c.trailColors.waiting == d.trailColors.waiting)  // bad values keep defaults
    let junk = OverlayConfig.parse(Data(#"{"overlay":{"cursor":{"trail":"rainbow","gap":-1,"trailColors":"x"}}}"#.utf8)).cursor
    #expect(junk.trail == .state && junk.gap == 0 && junk.trailColors == d.trailColors)
    #expect(OverlayConfig.parse(Data(#"{"overlay":{"cursor":{"trail":"ink","style":"classic"}}}"#.utf8)).cursor.trail == .ink)
}

@Test func trailConfigWritesOnlyChanges() throws {
    var c = OverlayConfig()
    c.cursor.trail = .ink
    c.cursor.gap = 0.1 + 0.2
    c.cursor.trailColors.waiting = RGBA(hex: "#ABCDEF")!
    var root: [String: Any] = [:]
    c.store(in: &root)
    let cursor = (root["overlay"] as! [String: Any])["cursor"] as! [String: Any]
    #expect(cursor["trail"] as? String == "ink" && cursor["gap"] as? Double == 0.3)
    #expect(NSDictionary(dictionary: cursor["trailColors"] as! [String: Any]).isEqual(to: ["waiting": "#abcdef"]))
    #expect(cursor["style"] == nil)                                             // `two` is the default
    var back = c; back.cursor.gap = 0.3
    #expect(OverlayConfig.parse(try JSONSerialization.data(withJSONObject: root)) == back)
}

@Test func stateMachineMapsActivityToStates() {
    let app = AppRef(pid: 1, bundleIdentifier: "x", session: "conv-a")
    var m = AgentStateMachine()
    m.apply(.sessionStarted(app), at: 0)
    #expect(m.state(at: 0) == .observing && m.session == "conv-a")
    m.apply(.willAct(app, kind: "click", screenPoint: nil), at: 1)
    #expect(m.state(at: 1.5) == .acting && m.nextChange(after: 1.5) == nil)
    m.apply(.didAct(app, kind: "click", screenPoint: nil), at: 2)
    #expect(m.state(at: 2.1) == .acting)                                        // short hold so a click still reads
    #expect(m.nextChange(after: 2.1) == 2 + AgentStateMachine.actingHold)
    #expect(m.state(at: 2.5) == .observing)                                     // idle in session
    // Esc: paused until the agent does something again.
    m.apply(.stoppedByUser, at: 5)
    #expect(m.state(at: 5) == .paused)
    m.apply(.observed(app), at: 6)
    #expect(m.state(at: 6) == .observing)
}

@Test func errorShowsForItsHoldThenReturnsToThePreviousState() {
    let app = AppRef(pid: 1, bundleIdentifier: "x")
    var m = AgentStateMachine()
    m.apply(.stoppedByUser, at: 0)
    m.apply(.actionFailed(app, kind: "gate"), at: 1)                            // refused while paused
    #expect(m.state(at: 1) == .error && m.state(at: 2.19) == .error)
    #expect(m.nextChange(after: 1) == 1 + AgentStateMachine.errorHold)
    #expect(m.state(at: 2.21) == .paused)                                       // back to what it was
    // A failure mid-action does not leave the trail stuck on acting.
    m.apply(.willAct(app, kind: "type", screenPoint: nil), at: 3)
    m.apply(.actionFailed(app, kind: "perform"), at: 3.1)
    #expect(m.state(at: 3.2) == .error && m.state(at: 4.4) == .observing)
}

@Test func trailPaintPerMode() {
    var c = OverlayConfig()
    let k = c.cursor.trailColors
    #expect(c.trailPaint(.acting, session: nil) == .solid(k.acting))
    #expect(c.trailPaint(.observing, session: nil) == .solid(k.observing))
    #expect(c.trailPaint(.waiting, session: nil) == .solid(k.waiting))
    #expect(c.trailPaint(.error, session: nil) == .solid(k.error))
    #expect(c.trailPaint(.paused, session: nil) == .hollow)
    c.cursor.trail = .session
    let a = OverlayConfig.sessionColor("conv-a")!
    #expect(OverlayConfig.sessionColor("conv-a") == a)                          // stable
    #expect(Set(["a", "b", "c", "d", "e", "f", "g", "h"].compactMap { OverlayConfig.sessionColor($0)?.hex }).count > 2)
    #expect(c.trailPaint(.acting, session: "conv-a") == .solid(a) && c.trailPaint(.observing, session: "conv-a") == .solid(a))
    #expect(c.trailPaint(.waiting, session: "conv-a") == .solid(k.waiting) && c.trailPaint(.paused, session: "conv-a") == .hollow)
    #expect(c.trailPaint(.acting, session: nil) == .solid(k.acting))
    c.cursor.trail = .ink
    #expect(AgentState.allCases.filter { $0 != .paused }.allSatisfy { c.trailPaint($0, session: "x") == .solid(k.acting) })
    #expect(c.trailPaint(.paused, session: nil) == .hollow)
}

@Test func markGeometryCutsTheTrailingPointer() {
    #expect(abs(Artwork.markOffset - 8.556) < 0.01)
    let p = Artwork.pointer.boundingBox
    #expect(p.minX > 0.5 && p.minX < 1.5 && p.maxX > 20 && p.maxY > 20)
    let m = Artwork.mark(clearance: 1.5)
    // A point of the trailing pointer just outside the front's edge is cut; one far from it is kept.
    #expect(!m.trail.contains(CGPoint(x: 13, y: 13.5)))
    #expect(m.trail.contains(CGPoint(x: 20, y: 20)))
    #expect(Artwork.mark(clearance: 0).trail.contains(CGPoint(x: 13, y: 13.5)))
    let two = Artwork.cursorPath(.two).boundingBox
    #expect(two.width > 22 && two.width < 26 && two.minX > 0)                  // ≈ 30 units × 0.8 pt, tip at the hotspot
    #expect(Artwork.innerRing(m.trail, width: 2).boundingBox.width <= m.trail.boundingBox.width + 0.01)
}

// MARK: - Presence

@Test func presenceParsesLenientlyAndDefaultsToMenuBar() {
    #expect(OverlayConfig().presence == .menubar && !OverlayConfig().titleCardsLarge)
    func p(_ v: String, ui: String = "") -> OverlayConfig {
        OverlayConfig.parse(Data(#"{"overlay":{"presence":\#(v)}\#(ui)}"#.utf8))
    }
    #expect(p(#""Menu Bar""#).presence == .menubar)
    #expect(p(#""BANNER""#).presence == .banner)
    // Old values map leniently; "loud" keeps its large title cards unless `ui.titleCards` says otherwise.
    #expect(p(#""ambient""#).presence == .menubar)
    #expect(p(#""notch""#).presence == .menubar && p(#""Notch""#).presence == .menubar)
    #expect(p(#""balanced""#).presence == .banner && !p(#""balanced""#).titleCardsLarge)
    #expect(p(#""loud""#).presence == .banner && p(#""loud""#).titleCardsLarge)
    #expect(!p(#""loud""#, ui: #","ui":{"titleCards":"small"}"#).titleCardsLarge)
    #expect(p(#""menubar""#, ui: #","ui":{"titleCards":"LARGE"}"#).titleCardsLarge)
    #expect(OverlayConfig.parse(Data(#"{"ui":{"titleCards":"large"}}"#.utf8)).titleCardsLarge)
    #expect(p(#""shouty""#).presence == .menubar)
    #expect(p("3").presence == .menubar)
    // Written only when not the default, and read back; "loud" is written back as banner + ui.titleCards.
    var root: [String: Any] = ["overlay": ["future": 1, "presence": "loud"], "ui": ["stopToast": false]]
    var c = OverlayConfig.parse(try! JSONSerialization.data(withJSONObject: root))
    c.store(in: &root)
    #expect((root["overlay"] as? [String: Any])?["presence"] as? String == "banner")
    #expect((root["ui"] as? [String: Any])?["titleCards"] as? String == "large")
    #expect((root["ui"] as? [String: Any])?["stopToast"] as? Bool == false)
    #expect((root["overlay"] as? [String: Any])?["future"] as? Int == 1)
    c = OverlayConfig()
    c.store(in: &root)
    #expect((root["overlay"] as? [String: Any])?["presence"] == nil && (root["ui"] as? [String: Any])?["titleCards"] == nil)
    c.presence = .banner
    c.store(in: &root)
    #expect(OverlayConfig.parse(try! JSONSerialization.data(withJSONObject: root)).presence == .banner)
}

@Test func surfacesPerPresenceMode() {
    let menubar = Surfaces(.menubar)
    #expect(!menubar.banner && menubar.viewerChip)
    #expect(menubar.consent == .statusItem && !menubar.consentInk && menubar.titleCard == .statusItem && !menubar.titleCardLarge)
    let banner = Surfaces(.banner)
    #expect(banner.banner && !banner.viewerChip)
    #expect(banner.consent == .center && !banner.consentInk && banner.titleCard == .top && !banner.titleCardLarge)
    // `ui.titleCards: "large"` (the old "loud"): the large black consent card and large centered title cards.
    let loud = Surfaces(.banner, titleCardsLarge: true)
    #expect(loud.banner && loud.consentInk && loud.consent == .center && loud.titleCardLarge && loud.titleCard == .center)
    // `banner.enabled: false` still hides the banner; menubar never shows it.
    var c = OverlayConfig()
    c.banner.enabled = false
    c.presence = .banner
    #expect(!c.surfaces.banner)
    c.banner.enabled = true
    #expect(c.surfaces.banner)
    c.presence = .menubar
    #expect(!c.surfaces.banner)
}

@Test func cardPlacementMath() {
    // 16" MacBook Pro: 1728 × 1117, menu bar bottom 1084. Cards drop 6 pt under the menu bar from the status item
    // (clamped on screen; top-center when unknown).
    let m16 = ScreenGeometry(frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), menuBarBottom: 1084)
    let card = CGSize(width: 400, height: 120)
    #expect(PresenceLayout.cardFrame(m16, size: card, placement: .statusItem, anchorX: 1400)
        == CGRect(x: 1200, y: 1084 - 6 - 120, width: 400, height: 120))
    #expect(PresenceLayout.cardFrame(m16, size: card, placement: .statusItem, anchorX: 1720).maxX == 1720)  // 8 pt inside
    #expect(PresenceLayout.cardFrame(m16, size: card, placement: .statusItem).midX == 864)                  // unknown: top-center
    // External display to the right, menu bar 24 pt.
    let ext = ScreenGeometry(frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080), menuBarBottom: 1056)
    #expect(PresenceLayout.cardFrame(ext, size: card, placement: .statusItem, anchorX: 3000)
        == CGRect(x: 2800, y: 1056 - 6 - 120, width: 400, height: 120))
    #expect(PresenceLayout.cardFrame(ext, size: CGSize(width: 200, height: 100), placement: .top).maxY == 1044)
    let centered = PresenceLayout.cardFrame(ext, size: CGSize(width: 200, height: 100), placement: .center)
    #expect(centered.midX == 1512 + 960 && centered.midY == 528)
}

// MARK: - Agent color (`cursor.color`)

@Test func agentColorPrecedenceAndRoundTrip() {
    #expect(OverlayConfig().agentColor == RGBA(hex: "#5b2dd6") && OverlayConfig().cursor.color == nil)
    func c(_ json: String) -> OverlayConfig { OverlayConfig.parse(Data(json.utf8)) }
    // Legacy keys still work: accentColor, then a hex cursor.fill; cursor.color wins over both.
    #expect(c(##"{"overlay":{"accentColor":"#ff8800"}}"##).agentColor == RGBA(hex: "#ff8800"))
    #expect(c(##"{"overlay":{"accentColor":"#ff8800","cursor":{"fill":"#00ff00"}}}"##).agentColor == RGBA(hex: "#00ff00"))
    #expect(c(##"{"overlay":{"accentColor":"#ff8800","cursor":{"fill":"#00ff00","color":"#2f5bff"}}}"##).agentColor == RGBA(hex: "#2f5bff"))
    #expect(c(#"{"overlay":{"cursor":{"color":"blue"}}}"#).cursor.color == nil)
    // Written only when set; read back.
    var root: [String: Any] = [:]
    var o = OverlayConfig()
    o.store(in: &root)
    #expect(((root["overlay"] as? [String: Any])?["cursor"] as? [String: Any])?["color"] == nil)
    o.cursor.color = RGBA(hex: "#FF2D95")
    o.store(in: &root)
    #expect(((root["overlay"] as? [String: Any])?["cursor"] as? [String: Any])?["color"] as? String == "#ff2d95")
    #expect(OverlayConfig.parse(try! JSONSerialization.data(withJSONObject: root)).agentColor == RGBA(hex: "#ff2d95"))
}

@Test func legibleVariantMeetsContrast() {
    let dark = RGBA.darkBar
    for hex in ["#5b2dd6", "#0a0a0a", "#2f5bff", "#ff2d95", "#ff8a00", "#ffffff", "#000080"] {
        let v = RGBA(hex: hex)!.legible(on: dark)
        #expect(v.contrast(dark) >= 3, "\(hex) → \(v.hex)")
        #expect(RGBA(hex: hex)!.legible(on: .lightBar).contrast(.lightBar) >= 3)
    }
    // Already legible colors are untouched; violet gets lighter on dark menu bars.
    #expect(RGBA(hex: "#ffffff")!.legible(on: dark) == RGBA(hex: "#ffffff"))
    #expect(Brand.violet.legible(on: .lightBar) == Brand.violet)
    let v = Brand.violet.legible(on: dark)
    #expect(v.luminance > Brand.violet.luminance && v.contrast(dark) < 4)  // just enough, still violet
    // WCAG reference values.
    #expect(abs(RGBA(r: 0, g: 0, b: 0).contrast(RGBA(r: 1, g: 1, b: 1)) - 21) < 0.01)
}

// MARK: - Trailing pointer: fixed color

@Test func fixedTrailColorAndStates() {
    func c(_ json: String) -> OverlayConfig { OverlayConfig.parse(Data(json.utf8)) }
    let fixed = c(##"{"overlay":{"cursor":{"trail":"fixed","trailColor":"#ff2d95"}}}"##)
    let pink = RGBA(hex: "#ff2d95")!
    #expect(fixed.cursor.trail == .fixed && fixed.cursor.trailStates)
    #expect(fixed.trailPaint(.acting, session: nil) == .solid(pink) && fixed.trailPaint(.observing, session: nil) == .solid(pink))
    // Waiting / error / paused still override while trailStates is on (the default)…
    #expect(fixed.trailPaint(.waiting, session: nil) == .solid(fixed.cursor.trailColors.waiting))
    #expect(fixed.trailPaint(.error, session: nil) == .solid(fixed.cursor.trailColors.error))
    #expect(fixed.trailPaint(.paused, session: nil) == .hollow)
    // …and never with trailStates off.
    let always = c(##"{"overlay":{"cursor":{"trail":"fixed","trailColor":"#ff2d95","trailStates":false}}}"##)
    for s in AgentState.allCases { #expect(always.trailPaint(s, session: nil) == .solid(pink)) }
    // Defaults are not written; set values round-trip.
    var root: [String: Any] = [:]
    OverlayConfig().store(in: &root)
    #expect(root["overlay"] == nil)
    always.store(in: &root)
    let back = OverlayConfig.parse(try! JSONSerialization.data(withJSONObject: root))
    #expect(back.cursor.trail == .fixed && back.cursor.trailColor == pink && !back.cursor.trailStates)
    // The menu-bar glyph follows: fixed color while acting / observing, made legible on the bar.
    let g = MarkGlyph.forState(.acting, dark: true, config: fixed)
    #expect(g.trail == .color(pink.legible(on: .darkBar)))
    #expect(MarkGlyph.forState(.waiting, dark: false, config: fixed).trail == .color(fixed.cursor.trailColors.waiting))
    #expect(MarkGlyph.forState(.waiting, dark: false, config: always).trail == .color(pink.legible(on: .lightBar)))
    #expect(MarkGlyph.forState(nil, dark: false, config: fixed).template)
}

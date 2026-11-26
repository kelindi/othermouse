import CoreGraphics
import Foundation

/// `~/.tcu/config.json` key `overlay`. Every field is optional; missing, malformed or
/// out-of-range values fall back to the defaults (numbers are clamped) so a bad config never breaks the
/// overlay. Defaults draw the "two" mark cursor; the `classic` style is a graphite arrow in a soft halo.
public struct OverlayConfig: Equatable, Sendable {
    public var accentColor: RGBA = RGBA(hex: "#5b2dd6")!
    public var rightToLeft = false
    public var locale = "en"
    public var usingComputer = "Your agent is using your Mac"
    public var escToCancel = "esc to stop"
    /// How the overlay says an agent is working: `menubar` (only the cursor and the state-colored
    /// menu-bar item; cards drop from the status item) or `banner` (the slim pill + corner viewer). Old values map:
    /// notch / ambient → menubar, balanced / loud → banner.
    public var presence = Presence.menubar
    /// `ui.titleCards: "large"` (or the old `presence: "loud"`): large centered title cards and the black consent card.
    public var titleCardsLarge = false
    public var cursor = Cursor()
    public var motion = Motion()
    public var click = Click()
    public var banner = Banner()
    public var viewer = Viewer()

    public enum Presence: String, Sendable, CaseIterable { case menubar, banner }

    public enum CursorStyle: String, Sendable, CaseIterable { case two, classic, arrow, dot }
    /// What the `two` cursor's trailing pointer color means: the agent's state, which agent (a stable color per
    /// conversation), nothing (always the acting color), or one chosen color (`trailColor`).
    public enum TrailMode: String, Sendable, CaseIterable { case state, session, ink, fixed }
    public struct TrailColors: Equatable, Sendable {
        public init() {}
        public var acting = RGBA(hex: "#0a0a0a")!      // clicking, typing, scrolling, dragging
        public var observing = RGBA(hex: "#9dff3a")!   // reading state / screenshots, idle in a session
        public var waiting = RGBA(hex: "#ffb000")!     // Other Mouse needs something from you
        public var error = RGBA(hex: "#ff2a1f")!       // an action was refused or failed (shown 1.2 s)
    }
    /// `auto` = the `classic` graphite (adapts to light/dark), `accent` = `accentColor`, else a hex color.
    public enum Paint: Equatable, Sendable { case auto, accent, color(RGBA) }

    public struct Cursor: Equatable, Sendable {
        public init() {}
        public var enabled = true
        /// The agent's (front) pointer color. Nil = not set: the legacy `cursor.fill` hex or `accentColor` (#5b2dd6).
        public var color: RGBA?
        public var style = CursorStyle.two
        public var scale = 1.0              // 0.5 … 3
        public var fill = Paint.auto
        public var outline = RGBA(r: 1, g: 1, b: 1, a: 0.8)
        public var outlineWidth = 1.5       // 0 … 4 pt
        public var fog = true               // the soft dark halo that keeps it visible on any background
        public var fogOpacity = 0.3         // 0 … 1, darkness at the center of the halo
        public var fogRadius = 21.0         // 0 … 60 pt
        public var trail = TrailMode.state  // `two` only
        public var trailColors = TrailColors()
        /// `trail: "fixed"`: the trailing pointer's color, and whether waiting / error / paused still override it.
        public var trailColor = RGBA(hex: "#0a0a0a")!
        public var trailStates = true
        public var gap = 1.5                // 0 … 3 mark units; clear space between the two pointers' outlines
    }

    public struct Motion: Equatable, Sendable {
        public init() {}
        public var speed = 1.0              // 0.25 … 4; divides the spring response
        public var damping = 0.9            // 0.5 … 1 (spring damping fraction)
        public var arc = 0.28               // 0 … 0.6; bow of the path as a fraction of the distance
        public var rotate = true            // turn toward the direction of travel
        public var stretch = true           // stretch along the velocity, squash across it
        public var maxWaitMs = 600.0        // 0 … 2000; how long an action waits for the cursor to arrive
    }

    public struct Click: Equatable, Sendable {
        public init() {}
        public var press = true
        public var pressScale = 0.7         // 0.4 … 1
        public var ripple = false           // accent ring at the action point
        public var rippleColor = Paint.accent
    }

    public enum BannerPosition: String, Sendable, CaseIterable { case top, bottom }
    /// `auto` follows the system (dark pill in Dark Mode); `light`/`dark` pin one look.
    public enum BannerAppearance: String, Sendable, CaseIterable { case auto, light, dark }
    public struct Banner: Equatable, Sendable {
        public init() {}
        public var enabled = true
        public var position = BannerPosition.top
        public var appearance = BannerAppearance.auto
    }

    public enum ViewerMode: String, Sendable, CaseIterable { case auto, always, never }
    public enum Corner: String, Sendable, CaseIterable { case bottomRight, bottomLeft, topRight, topLeft }
    public struct Viewer: Equatable, Sendable {
        public init() {}
        public var mode = ViewerMode.auto
        public var size = 320.0             // 120 … 1000 pt; the video fits a square of this side (drag a corner to change it)
        public var corner = Corner.bottomRight
        public var showCursor = true        // draw the agent cursor inside the live view
        public static let sizeRange = 120.0...1000.0
    }

    public init() {}

    /// Which surfaces show for `presence`. Pure, so it is unit-tested.
    public var surfaces: Surfaces { Surfaces(presence, bannerEnabled: banner.enabled, titleCardsLarge: titleCardsLarge) }

    /// The agent's pointer color: `cursor.color`, else the legacy `cursor.fill` hex, else `accentColor`.
    public var agentColor: RGBA {
        if let c = cursor.color { return c }
        if case .color(let v) = cursor.fill { return v }
        return accentColor
    }

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tcu/config.json")
    }

    public static func load(from url: URL = defaultURL) -> OverlayConfig {
        guard let data = try? Data(contentsOf: url) else { return OverlayConfig() }
        return parse(data)
    }

    /// The config, re-read whenever the file's modification date changes (cheap stat per call), so
    /// edits from a settings app apply without restarting the service.
    public static func current(url: URL = defaultURL) -> OverlayConfig {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
        cache.lock.lock(); defer { cache.lock.unlock() }
        if let c = cache.value, cache.mtime == mtime, cache.url == url { return c }
        let c = load(from: url)
        cache.value = c; cache.mtime = mtime; cache.url = url
        return c
    }
    private final class Cache: @unchecked Sendable {
        let lock = NSLock(); var value: OverlayConfig?; var mtime: Date?; var url: URL?
    }
    private static let cache = Cache()

    /// Parses the whole config file: the `overlay` object, plus the legacy top-level `viewer: "off"`.
    public static func parse(_ data: Data) -> OverlayConfig {
        var c = OverlayConfig()
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return c }
        if (root["viewer"] as? String) == "off" { c.viewer.mode = .never }
        let titleCards = ((root["ui"] as? [String: Any])?["titleCards"] as? String)?.lowercased()
        c.titleCardsLarge = titleCards == "large"
        guard let o = root["overlay"] as? [String: Any] else { return c }
        if let s = o["accentColor"] as? String, let rgba = RGBA(hex: s) { c.accentColor = rgba }
        if let s = o["direction"] as? String { c.rightToLeft = s.lowercased() == "rtl" }
        if let s = o["locale"] as? String, !s.isEmpty { c.locale = s }
        if let s = (o["presence"] as? String)?.lowercased().filter(\.isLetter) {
            switch s {
            case "notch", "ambient": c.presence = .menubar
            case "balanced": c.presence = .banner
            case "loud": c.presence = .banner; if titleCards == nil { c.titleCardsLarge = true }  // ui.titleCards wins
            default: if let e = Presence(rawValue: s) { c.presence = e }
            }
        }
        if let strings = o["strings"] as? [String: Any] {
            if let s = strings["usingComputer"] as? String, !s.isEmpty { c.usingComputer = s }
            if let s = strings["escToCancel"] as? String, !s.isEmpty { c.escToCancel = s }
        }
        let cur = o["cursor"] as? [String: Any] ?? [:]
        set(&c.cursor.enabled, cur["enabled"])
        if let s = cur["color"] as? String, let v = RGBA(hex: s) { c.cursor.color = v }
        let style = cur["style"] as? String
        set(&c.cursor.style, style)
        set(&c.cursor.scale, cur["scale"], 0.5...3)
        set(&c.cursor.fill, cur["fill"])
        if let s = cur["outline"] as? String, let v = RGBA(hex: s) { c.cursor.outline = v }
        set(&c.cursor.outlineWidth, cur["outlineWidth"], 0...4)
        set(&c.cursor.fog, cur["fog"])
        set(&c.cursor.fogOpacity, cur["fogOpacity"], 0...1)
        set(&c.cursor.fogRadius, cur["fogRadius"], 0...60)
        set(&c.cursor.trail, cur["trail"])
        if let s = cur["trailColor"] as? String, let v = RGBA(hex: s) { c.cursor.trailColor = v }
        set(&c.cursor.trailStates, cur["trailStates"])
        let tc = cur["trailColors"] as? [String: Any] ?? [:]
        for (key, path) in TrailColors.keys {
            if let s = tc[key] as? String, let v = RGBA(hex: s) { c.cursor.trailColors[keyPath: path] = v }
        }
        set(&c.cursor.gap, cur["gap"], 0...3)
        let m = o["motion"] as? [String: Any] ?? [:]
        set(&c.motion.speed, m["speed"], 0.25...4)
        set(&c.motion.damping, m["damping"], 0.5...1)
        set(&c.motion.arc, m["arc"], 0...0.6)
        set(&c.motion.rotate, m["rotate"])
        set(&c.motion.stretch, m["stretch"])
        set(&c.motion.maxWaitMs, m["maxWaitMs"], 0...2000)
        let k = o["click"] as? [String: Any] ?? [:]
        set(&c.click.press, k["press"])
        set(&c.click.pressScale, k["pressScale"], 0.4...1)
        set(&c.click.ripple, k["ripple"])
        set(&c.click.rippleColor, k["rippleColor"])
        let b = o["banner"] as? [String: Any] ?? [:]
        set(&c.banner.enabled, b["enabled"])
        set(&c.banner.position, b["position"])
        if let s = b["appearance"] as? String, let e = BannerAppearance(rawValue: s.lowercased()) { c.banner.appearance = e }
        let v = o["viewer"] as? [String: Any] ?? [:]
        set(&c.viewer.mode, v["mode"])
        set(&c.viewer.size, v["size"], Viewer.sizeRange)
        set(&c.viewer.corner, v["corner"])
        set(&c.viewer.showCursor, v["showCursor"])
        return c
    }

    private static func set(_ x: inout Double, _ v: Any?, _ range: ClosedRange<Double>) {
        if let n = v as? NSNumber, !(v is Bool), n.doubleValue.isFinite { x = min(max(n.doubleValue, range.lowerBound), range.upperBound) }
    }
    private static func set(_ x: inout Bool, _ v: Any?) {
        if let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { x = n.boolValue }
    }
    private static func set<E: RawRepresentable>(_ x: inout E, _ v: Any?) where E.RawValue == String {
        if let s = v as? String, let e = E(rawValue: s) { x = e }
    }
    private static func set(_ x: inout Paint, _ v: Any?) {
        guard let s = v as? String else { return }
        switch s { case "auto": x = .auto; case "accent": x = .accent; default: if let c = RGBA(hex: s) { x = .color(c) } }
    }
}

/// What the overlay shows for a presence mode.
public struct Surfaces: Equatable, Sendable {
    public enum Placement: Equatable, Sendable {
        case statusItem  // just under the menu bar, at the status item's x (top-center if unknown)
        case top         // top-center, 12 pt under the menu bar
        case center      // center of the screen
    }
    /// The slim "using your computer" pill (`banner.enabled` still turns it off).
    public var banner: Bool
    /// The live viewer rests as a small chip and expands on hover.
    public var viewerChip: Bool
    /// Where the consent card appears, and whether it is the large black version.
    public var consent: Placement
    public var consentInk: Bool
    /// The "Stopped" / "Take 03 saved" pills: where, and large or small.
    public var titleCard: Placement
    public var titleCardLarge: Bool

    public init(_ presence: OverlayConfig.Presence, bannerEnabled: Bool = true, titleCardsLarge: Bool = false) {
        switch presence {
        case .menubar:
            (banner, viewerChip, consent, titleCard) = (false, true, .statusItem, .statusItem)
        case .banner:
            (banner, viewerChip, consent, titleCard) = (bannerEnabled, false, .center, .top)
        }
        (consentInk, titleCardLarge) = (titleCardsLarge, titleCardsLarge)
        if titleCardsLarge { (consent, titleCard) = (.center, .center) }
    }
}

extension OverlayConfig.TrailColors {
    /// JSON key → field, in display order.
    public static var keys: [(String, WritableKeyPath<Self, RGBA>)] {
        [("acting", \.acting), ("observing", \.observing), ("waiting", \.waiting), ("error", \.error)]
    }
}

/// sRGB color parsed from `#rgb`, `#rrggbb` or `#rrggbbaa`.
public struct RGBA: Equatable, Sendable {
    public var r, g, b, a: Double
    public init(r: Double, g: Double, b: Double, a: Double = 1) { self.r = r; self.g = g; self.b = b; self.a = a }

    public init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
        let n = s.count == 6 ? (v << 8) | 0xff : v
        r = Double((n >> 24) & 0xff) / 255; g = Double((n >> 16) & 0xff) / 255
        b = Double((n >> 8) & 0xff) / 255; a = Double(n & 0xff) / 255
    }

    public var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
    public func alpha(_ x: Double) -> RGBA { RGBA(r: r, g: g, b: b, a: x) }

    /// WCAG relative luminance (alpha ignored).
    public var luminance: Double {
        func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }
    public func contrast(_ o: RGBA) -> Double {
        let (x, y) = (luminance, o.luminance)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
    public func mixed(_ o: RGBA, _ t: Double) -> RGBA {
        RGBA(r: r + (o.r - r) * t, g: g + (o.g - g) * t, b: b + (o.b - b) * t, a: a)
    }

    /// This color mixed toward white (on a dark `background`) or black (on a light one) in 5 % steps until it has
    /// `minContrast` against it, e.g. the agent color's variant for dark menu bars.
    public func legible(on background: RGBA, minContrast: Double = 3) -> RGBA {
        let toward = background.luminance < 0.18 ? RGBA(r: 1, g: 1, b: 1) : RGBA(r: 0, g: 0, b: 0)
        var t = 0.0, c = self
        while c.contrast(background) < minContrast, t < 1 { t = min(1, t + 0.05); c = mixed(toward, t) }
        return c
    }
    /// Dark menu bar (#1e1e1e) and light menu bar (#f6f6f6) references for `legible(on:)`.
    public static let darkBar = RGBA(hex: "#1e1e1e")!, lightBar = RGBA(hex: "#f6f6f6")!
}

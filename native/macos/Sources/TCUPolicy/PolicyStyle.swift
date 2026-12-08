import AppKit
import SwiftUI
import TCUOverlay

/// Look-and-feel of the policy UIs (consent card, permissions window, status item, stop toast).
/// `~/.tcu/config.json` key `ui`; every field optional, bad values fall back to the defaults.
public struct PolicyUIConfig: Equatable, Sendable {
    /// The active "Computer Use" circle in the status menu (brand lime; the menu-bar glyph shows state itself).
    public var activeColor = "#9dff3a"
    /// Show the "Paused" / "Resumed" card when the user pauses or resumes Other Mouse.
    public var stopToast = true

    public init() {}

    public static func parse(_ data: Data) -> PolicyUIConfig {
        var c = PolicyUIConfig()
        let ui = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["ui"] as? [String: Any] ?? [:]
        if let hex = ui["activeColor"] as? String, PolicyStyle.color(hex: hex) != nil { c.activeColor = hex }
        if let toast = ui["stopToast"] as? Bool { c.stopToast = toast }
        return c
    }

    /// Read on every use (menu open, stop); cache if it ever shows in a profile.
    public static func load() -> PolicyUIConfig {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tcu/config.json")
        return (try? Data(contentsOf: url)).map(parse) ?? PolicyUIConfig()
    }

    var activeNSColor: NSColor { PolicyStyle.color(hex: activeColor) ?? .systemGreen }

    /// Writes into a parsed config file with the same policy as `OverlayConfig.store(in:)`: defaults are
    /// removed, other values written, unknown keys kept.
    public func store(in root: inout [String: Any]) {
        if !(root["ui"] is [String: Any]) { root["ui"] = nil }
        let d = PolicyUIConfig()
        ConfigFile.set(&root, ["ui", "activeColor"], activeColor.lowercased() == d.activeColor ? nil : activeColor.lowercased())
        ConfigFile.set(&root, ["ui", "stopToast"], stopToast == d.stopToast ? nil : stopToast)
    }
}

enum PolicyStyle {
    static let productName = "Other Mouse"

    static func color(hex: String) -> NSColor? {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        return NSColor(srgbRed: CGFloat(v >> 16 & 0xff) / 255, green: CGFloat(v >> 8 & 0xff) / 255,
                       blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }

    static func drawMark(_ ctx: CGContext, front: CGColor, trail: CGColor, frontHollow: Bool = false) {
        Brand.drawMark(ctx, front: front, trail: trail, frontHollow: frontHollow)
    }

    /// What the menu-bar glyph shows for `state` (TCUOverlay `MarkGlyph`, shared with the banner).
    typealias StatusGlyph = MarkGlyph

    /// 18 × 18 pt menu-bar glyph for `state`, its front pointer in the
    /// agent color (`cursor.color`) and the trailing pointer's fixed color when set. Colored glyphs pick their palette when drawn, from the menu bar's appearance, so
    /// they follow light/dark menu bars live.
    static func statusImage(_ state: AgentState?, config: OverlayConfig = OverlayConfig.current()) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let g = StatusGlyph.forState(state, dark: dark, config: config)
            ctx.translateBy(x: 1.15, y: 1.15)
            ctx.scaleBy(x: 16 / 30.4, y: 16 / 30.4)
            drawMark(ctx, front: g.cgColor(g.front, dark: dark), trail: g.cgColor(g.trail, dark: dark), frontHollow: g.frontHollow)
            return true
        }
        image.isTemplate = StatusGlyph.forState(state, dark: false).template
        image.accessibilityDescription = productName + (state.map { " — \($0.rawValue)" } ?? "")
        return image
    }

    /// PNG of a window including its title bar, drawn offscreen (no Screen Recording needed).
    @MainActor
    static func snapshot(_ window: NSWindow, to url: URL) {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// PNG of a standalone view, drawn offscreen.
    @MainActor
    static func snapshot(_ view: NSView, to url: URL) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

// MARK: - Brand tokens for the policy UIs (one place to restyle them)

extension PolicyStyle {
    /// SwiftUI versions of the brand palette (dynamic: light / dark).
    static let paper = Color(nsColor: Brand.paperColor)
    static let ink = Color(nsColor: Brand.inkColor)
    static let rule = Color(nsColor: Brand.ruleColor)
    static let soft = Color(nsColor: Brand.softColor)
    static let muted = Color(nsColor: Brand.mutedColor)
    static let well = Color(nsColor: Brand.wellColor)
    static let red = Color(nsColor: Brand.red.nsColor)
    static let granted = Color(nsColor: RGBA(hex: "#30a46c")!.nsColor)

    /// Display type in SwiftUI: Times New Roman Bold, condensed to 80 % and tracked −0.05 em. `scaleEffect` keeps
    /// the layout width of the uncondensed text, so callers center it (it is only used for short titles).
    struct Display: View {
        let text: String
        let size: CGFloat
        var color: Color = PolicyStyle.ink
        /// Where the condensed text sits in its box: `.leading` for a left-aligned heading.
        var anchor: UnitPoint = .center
        init(_ text: String, size: CGFloat, color: Color = PolicyStyle.ink, anchor: UnitPoint = .center) {
            self.text = text; self.size = size; self.color = color; self.anchor = anchor
        }
        var body: some View {
            Text(text)
                .font(.custom("TimesNewRomanPS-BoldMT", size: size))
                .kerning(Brand.displayKern(size))
                .foregroundStyle(color)
                .scaleEffect(x: 0.8, y: 1, anchor: anchor)
                .accessibilityAddTraits(.isHeader)
        }
    }

    static func text(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> Font { Font(Brand.text(size, weight)) }
    static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> Font { Font(Brand.mono(size, weight)) }

    /// The mark at `side` points for SwiftUI (light/dark palette picked when drawn).
    static func mark(_ state: AgentState?, side: CGFloat, onDark: Bool? = nil) -> Image {
        let img = Brand.markImage(state, side: side, onDark: onDark)
        img.isTemplate = false
        return Image(nsImage: img)
    }

    /// The Settings window.
    enum Settings {
        static let width: CGFloat = 480
        static let titleBarHeight: CGFloat = 32
        static let padding: CGFloat = 22
        static let stageHeight: CGFloat = 178
        static let stageRadius: CGFloat = 9
        static let rowHeight: CGFloat = 40
        static let sectionGap: CGFloat = 18
    }
}

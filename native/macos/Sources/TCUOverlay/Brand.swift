import AppKit
import CoreText

/// The brand system shared by every user-facing surface: palette, type and the mark glyph. Policy UIs
/// keep their own tokens in `PolicyStyle` (TCUPolicy) and build on these.
public enum Brand {
    // MARK: Palette

    public static let ink = RGBA(hex: "#0a0a0a")!
    public static let paper = RGBA(hex: "#ffffff")!
    public static let rule = RGBA(hex: "#e8e8e6")!
    public static let ruleDark = RGBA(hex: "#2a2a2a")!
    public static let soft = RGBA(hex: "#737373")!
    public static let muted = RGBA(hex: "#9a9a9a")!
    public static let lime = RGBA(hex: "#9dff3a")!      // live
    public static let violet = RGBA(hex: "#5b2dd6")!    // the agent (default `cursor.color`), focus
    /// The one red: stop, error, destructive.
    public static let red = RGBA(hex: "#ff2a1f")!
    /// Paper in Dark Mode (cards, Settings) and the foreground of colored glyphs on light / dark surfaces.
    public static let paperDark = RGBA(hex: "#1b1b1b")!
    public static let inkFG = RGBA(hex: "#141414")!, lightFG = RGBA(hex: "#f2f2f2")!

    /// `light` in Light Mode, `dark` in Dark Mode, resolved whenever AppKit draws.
    public static func dynamic(_ light: RGBA, _ dark: RGBA) -> NSColor {
        NSColor(name: nil) { $0.isDark ? dark.nsColor : light.nsColor }
    }
    public static let paperColor = dynamic(paper, paperDark)
    public static let inkColor = dynamic(ink, RGBA(hex: "#ececec")!)
    public static let ruleColor = dynamic(rule, ruleDark)
    public static let softColor = dynamic(soft, RGBA(hex: "#8e8e8e")!)
    public static let mutedColor = dynamic(muted, RGBA(hex: "#5e5e5e")!)
    /// The grey well behind previews and segmented controls.
    public static let wellColor = dynamic(RGBA(hex: "#f6f6f4")!, RGBA(hex: "#222222")!)

    // MARK: Type

    /// Display: Times New Roman Bold, for short titles only. Condense it with `displayString`.
    public static func display(_ size: CGFloat) -> NSFont {
        NSFont(name: "TimesNewRomanPS-BoldMT", size: size) ?? .boldSystemFont(ofSize: size)
    }
    /// `.expansion` is the log of the horizontal scale: ln 0.8 ≈ −0.223 condenses the glyphs to 80 %.
    public static let displayExpansion = -0.223
    /// Tracking that goes with `display` (−0.05 em).
    public static func displayKern(_ size: CGFloat) -> CGFloat { -0.05 * size }

    /// Text: Geist when bundled (Resources/fonts), else SF.
    public static func text(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        registerFonts()
        return NSFont(name: "Geist-" + weightName(weight), size: size) ?? .systemFont(ofSize: size, weight: weight)
    }
    /// Mono for captions and values: Geist Mono when bundled, else SF Mono.
    public static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        registerFonts()
        return NSFont(name: "GeistMono-" + weightName(weight), size: size) ?? .monospacedSystemFont(ofSize: size, weight: weight)
    }

    private static func weightName(_ w: NSFont.Weight) -> String {
        switch w {
        case ..<NSFont.Weight.regular: "Light"
        case ..<NSFont.Weight.medium: "Regular"
        case ..<NSFont.Weight.semibold: "Medium"
        case ..<NSFont.Weight.bold: "SemiBold"
        default: "Bold"
        }
    }

    /// Display-font attributed string (condensed serif, tight tracking).
    public static func displayString(_ s: String, size: CGFloat, color: NSColor) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: display(size), .kern: displayKern(size), .expansion: displayExpansion,
                                                    .foregroundColor: color])
    }

    /// Registers the bundled Geist TTFs for this process once: the app's `Contents/Resources/fonts` (copied by the
    /// Makefile), else the source tree's `Resources/fonts` for development builds. Missing fonts fall back to SF.
    public static func registerFonts() { _ = fontsRegistered }
    private static let fontsRegistered: Bool = {
        let dev = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/fonts").standardized
        let dirs = [Bundle.main.resourceURL?.appendingPathComponent("fonts"), dev].compactMap { $0 }
        guard let dir = dirs.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Geist-Variable.ttf").path) })
        else { return false }
        for name in ["Geist-Variable.ttf", "GeistMono-Variable.ttf"] {
            CTFontManagerRegisterFontsForURL(dir.appendingPathComponent(name) as CFURL, .process, nil)
        }
        return true
    }()

    // MARK: The mark glyph

    /// The mark drawn into `ctx` (y down, 30.4-unit box from the origin): trailing pointer with its knockout cut,
    /// then the front pointer, solid or hollow. Geometry of the menu-bar glyph (mask 5.2, strokes 0.6, hollow 2.4).
    public static func drawMark(_ ctx: CGContext, front: CGColor, trail: CGColor, frontHollow: Bool = false) {
        let m = Artwork.mark(clearance: 2.6, fatten: 0.6)
        ctx.addPath(m.trail)
        ctx.setFillColor(trail)
        ctx.fillPath()
        ctx.addPath(frontHollow ? Artwork.pointer.copy(strokingWithWidth: 2.4, lineCap: .round, lineJoin: .round, miterLimit: 10) : m.front)
        ctx.setFillColor(front)
        ctx.fillPath()
    }

    /// The mark for `state` (nil = idle) as an image of side `side`, its colors picked when drawn from the
    /// appearance it is drawn in (`onDark` forces the dark palette, e.g. on a dark banner). `config` gives the agent color
    /// (`cursor.color`) and the trail colors; default: the current config file.
    public static func markImage(_ state: AgentState?, side: CGFloat, onDark: Bool? = nil, config: OverlayConfig? = nil) -> NSImage {
        let config = config ?? OverlayConfig.current()
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let dark = onDark ?? NSAppearance.currentDrawing().isDark
            var g = MarkGlyph.forState(state, dark: dark, config: config)
            if onDark != nil { g.template = false }  // drawn in color on a known surface, never system-tinted
            let k = side / 18
            ctx.translateBy(x: 1.15 * k, y: 1.15 * k)
            ctx.scaleBy(x: 16 * k / 30.4, y: 16 * k / 30.4)
            drawMark(ctx, front: g.cgColor(g.front, dark: dark), trail: g.cgColor(g.trail, dark: dark), frontHollow: g.frontHollow)
            return true
        }
        image.isTemplate = onDark == nil && MarkGlyph.forState(state, dark: false).template
        image.accessibilityDescription = "Other Mouse" + (state.map { " — \($0.title)" } ?? "")
        return image
    }
}

/// What the mark glyph shows for `state` (nil = no session): menu bar, banner. Idle and paused are
/// template-like (one foreground color); the others are colored: the agent color (`cursor.color`, made legible on the
/// menu bar) on the front pointer, the trailing pointer in the foreground color while acting, else in the state's color.
public struct MarkGlyph: Equatable, Sendable {
    public enum Ink: Equatable, Sendable { case foreground, color(RGBA) }
    public var front: Ink, trail: Ink, frontHollow: Bool, template: Bool

    public init(front: Ink, trail: Ink, frontHollow: Bool, template: Bool) {
        self.front = front; self.trail = trail; self.frontHollow = frontHollow; self.template = template
    }

    public static func forState(_ state: AgentState?, dark: Bool, colors: OverlayConfig.TrailColors = .init(),
                                front: RGBA = Brand.violet) -> MarkGlyph {
        let violet = Ink.color(front.legible(on: dark ? .darkBar : .lightBar))
        switch state {
        case nil: return MarkGlyph(front: .foreground, trail: .foreground, frontHollow: false, template: true)
        case .paused?: return MarkGlyph(front: .foreground, trail: .foreground, frontHollow: true, template: true)
        case .acting?: return MarkGlyph(front: violet, trail: .foreground, frontHollow: false, template: false)
        case .observing?: return MarkGlyph(front: violet, trail: .color(colors.observing), frontHollow: false, template: false)
        case .waiting?: return MarkGlyph(front: violet, trail: .color(colors.waiting), frontHollow: false, template: false)
        case .error?: return MarkGlyph(front: violet, trail: .color(colors.error), frontHollow: false, template: false)
        }
    }

    /// The glyph for `config`: its agent color, and a fixed trailing color (`cursor.trail: "fixed"`) made legible on the
    /// menu bar; waiting / error still show their colors while `cursor.trailStates` is on.
    public static func forState(_ state: AgentState?, dark: Bool, config: OverlayConfig) -> MarkGlyph {
        var g = forState(state, dark: dark, colors: config.cursor.trailColors, front: config.agentColor)
        guard config.cursor.trail == .fixed, let s = state, !g.template,
              s == .acting || s == .observing || !config.cursor.trailStates else { return g }
        g.trail = .color(config.cursor.trailColor.legible(on: dark ? .darkBar : .lightBar))
        return g
    }

    /// Template images draw black (the system tints them); colored ones use the light or dark foreground.
    public func cgColor(_ ink: Ink, dark: Bool) -> CGColor {
        switch ink {
        case .color(let c): return c.cgColor
        case .foreground: return template ? CGColor(gray: 0, alpha: 1) : (dark ? Brand.lightFG : Brand.inkFG).cgColor
        }
    }
}

extension NSAppearance {
    public var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}

extension RGBA {
    public var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
}

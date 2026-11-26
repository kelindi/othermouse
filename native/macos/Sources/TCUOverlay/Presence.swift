import AppKit
import QuartzCore

// MARK: - Geometry (pure, unit-tested with fake screens)

/// What placement needs to know about a screen, in Cocoa global coordinates (y up).
public struct ScreenGeometry: Equatable, Sendable {
    public var frame: CGRect
    /// Bottom edge of the menu bar (`visibleFrame.maxY`); equals `frame.maxY` when the menu bar hides.
    public var menuBarBottom: CGFloat

    public init(frame: CGRect, menuBarBottom: CGFloat) {
        self.frame = frame; self.menuBarBottom = menuBarBottom
    }

    @MainActor public init(_ s: NSScreen) {
        self.init(frame: s.frame, menuBarBottom: s.visibleFrame.maxY)
    }
}

public enum PresenceLayout {
    /// Gap between the menu bar and a card dropped from it.
    public static let dropGap: CGFloat = 6

    /// A card of `size` at `placement`. `.statusItem` drops it just under the menu bar centered on `anchorX` (the
    /// status item; top-center if nil), `.top` 12 pt under the menu bar, `.center` in the middle of the area under
    /// the menu bar. Always kept 8 pt inside the screen.
    public static func cardFrame(_ g: ScreenGeometry, size: CGSize, placement: Surfaces.Placement, anchorX: CGFloat? = nil) -> CGRect {
        let top: CGFloat, x: CGFloat
        switch placement {
        case .statusItem:
            top = g.menuBarBottom - dropGap
            x = anchorX ?? g.frame.midX
        case .top:
            top = g.menuBarBottom - 12
            x = g.frame.midX
        case .center:
            top = (g.frame.minY + g.menuBarBottom) / 2 + size.height / 2
            x = g.frame.midX
        }
        let minX = g.frame.minX + 8, maxX = max(minX, g.frame.maxX - 8 - size.width)
        return CGRect(x: min(max((x - size.width / 2).rounded(), minX), maxX), y: (top - size.height).rounded(),
                      width: size.width, height: size.height)
    }
}

// MARK: - Status pill (the banner's row)

/// A layer-hosting row: the mark glyph colored by agent state, an attributed caption, and the lime live dot that
/// breathes while the agent acts (static under Reduce Motion). Layers only, so `layer.render(in:)` snapshots it.
@MainActor public final class StatusPillView: NSView {
    public let shape = CAShapeLayer()
    private let mark = CALayer(), text = CATextLayer(), dot = CALayer()
    public private(set) var state: AgentState?
    /// Agent and trail colors for the mark (nil: the current config file).
    public var config: OverlayConfig?
    private var onDark = true
    private var markSide: CGFloat = 12

    public override init(frame: CGRect) {
        super.init(frame: frame)
        layer = CALayer()
        wantsLayer = true
        for l in [shape, mark, text, dot] as [CALayer] {
            l.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "path": NSNull(), "frame": NSNull()]
            layer!.addSublayer(l)
        }
        text.actions?["string"] = NSNull()
        dot.backgroundColor = Brand.lime.cgColor
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { nil }

    public override var isFlipped: Bool { false }

    /// Lays the row out centered in `band` (view coordinates): mark, 6 pt, caption, 8 pt, dot.
    public func set(caption: NSAttributedString, state: AgentState?, onDark: Bool, band: CGRect, markSide: CGFloat = 12, dotSide: CGFloat = 5) {
        self.onDark = onDark
        self.markSide = markSide
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let size = caption.size()
        let w = Self.rowWidth(caption: caption, markSide: markSide, dotSide: dotSide)
        var x = (band.midX - w / 2).rounded()
        mark.frame = CGRect(x: x, y: (band.midY - markSide / 2).rounded(), width: markSide, height: markSide)
        x += markSide + 6
        text.contentsScale = scale
        text.string = caption
        text.frame = CGRect(x: x, y: (band.midY - size.height / 2).rounded() - 0.5, width: ceil(size.width) + 1, height: ceil(size.height) + 1)
        x += ceil(size.width) + 8
        dot.frame = CGRect(x: x, y: (band.midY - dotSide / 2).rounded(), width: dotSide, height: dotSide)
        dot.cornerRadius = dotSide / 2
        mark.contentsScale = scale
        setAccessibilityLabel(caption.string)
        self.state = nil
        setState(state)
    }

    public static func rowWidth(caption: NSAttributedString, markSide: CGFloat = 12, dotSide: CGFloat = 5) -> CGFloat {
        markSide + 6 + ceil(caption.size().width) + 8 + dotSide
    }

    /// Recolors the mark; the dot breathes only while acting.
    public func setState(_ s: AgentState?) {
        guard s != state || mark.contents == nil else { return }
        state = s
        let img = Brand.markImage(s, side: markSide, onDark: onDark, config: config)
        var r = CGRect(origin: .zero, size: CGSize(width: markSide * mark.contentsScale, height: markSide * mark.contentsScale))
        mark.contents = img.cgImage(forProposedRect: &r, context: nil, hints: nil)
        let breathe = s == .acting && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if breathe, dot.animation(forKey: "breathe") == nil {
            let b = CABasicAnimation(keyPath: "opacity")
            b.fromValue = 1; b.toValue = 0.3; b.duration = 1.4; b.autoreverses = true; b.repeatCount = .infinity
            b.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            dot.add(b, forKey: "breathe")
        } else if !breathe {
            dot.removeAnimation(forKey: "breathe")
        }
    }
}

// MARK: - Offscreen snapshots (UI demo)

extension NSView {
    /// PNG of this view's layer tree, drawn offscreen at `scale` (no Screen Recording needed). For layer-hosting
    /// views, which `cacheDisplay` does not draw.
    @MainActor public func layerPNG(scale: CGFloat = 2, background: CGColor? = nil) -> Data? {
        guard let layer, bounds.width > 0,
              let ctx = CGContext(data: nil, width: Int(bounds.width * scale), height: Int(bounds.height * scale), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        if let background { ctx.setFillColor(background); ctx.fill(bounds) }
        layer.render(in: ctx)
        guard let image = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}

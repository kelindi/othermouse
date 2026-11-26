import CoreGraphics
import Foundation

/// Our own artwork, drawn in code (no image assets). Geometry is y-down with the hotspot (the point
/// the agent acts on) at the origin.
public enum Artwork {
    /// Side of the cursor window: a 126 pt square (6 × the 21 pt fog radius).
    public static let canvas: CGFloat = 126

    /// The brand pointer, in mark units: a ~21-unit box, tip at the origin, y down.
    /// `nonisolated(unsafe)`: a CGPath is immutable once built.
    nonisolated(unsafe) public static let pointer: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 1.2, y: 1.4))
        p.addCurve(to: CGPoint(x: 2.4, y: 0.3), control1: CGPoint(x: 0.9, y: 0.6), control2: CGPoint(x: 1.6, y: -0.1))
        p.addLine(to: CGPoint(x: 20.2, y: 8.6))
        p.addCurve(to: CGPoint(x: 20.0, y: 10.8), control1: CGPoint(x: 21.2, y: 9.1), control2: CGPoint(x: 21.0, y: 10.5))
        p.addLine(to: CGPoint(x: 12.6, y: 12.8))
        p.addLine(to: CGPoint(x: 10.3, y: 20.3))
        p.addCurve(to: CGPoint(x: 8.2, y: 20.4), control1: CGPoint(x: 10.0, y: 21.3), control2: CGPoint(x: 8.6, y: 21.4))
        p.closeSubpath()
        return p
    }()
    /// The trailing pointer sits 0.55 cursor lengths (22 units) behind the front one, at 45° (down-right).
    public static let markOffset: CGFloat = 0.55 * 22 / 2.squareRoot()
    /// Points per mark unit for the `two` cursor at scale 1 (front pointer ≈ 17 pt).
    public static let twoUnit: CGFloat = 0.8

    /// The mark in units: the front pointer (fattened by a stroke of `fatten`) and the trailing pointer with
    /// everything within `clearance` of the front pointer's edge knocked out. Shared by the cursor, the menu-bar
    /// glyph and the menu's feature row, so the cut is real geometry (it can be outlined), not a mask.
    public static func mark(clearance: CGFloat, fatten: CGFloat = 0) -> (front: CGPath, trail: CGPath) {
        func grow(_ p: CGPath, _ w: CGFloat) -> CGPath {
            w > 0 ? p.union(p.copy(strokingWithWidth: w, lineCap: .round, lineJoin: .round, miterLimit: 10)) : p
        }
        var t = CGAffineTransform(translationX: markOffset, y: markOffset)
        let front = grow(pointer, fatten)
        let back = front.copy(using: &t)!
        return (front, back.subtracting(grow(pointer, 2 * clearance)))
    }

    /// A band `width` wide just inside `path`'s edge (the hollow "stopped" pointer).
    public static func innerRing(_ path: CGPath, width: CGFloat) -> CGPath {
        path.intersection(path.copy(strokingWithWidth: 2 * width, lineCap: .round, lineJoin: .round, miterLimit: 10))
    }

    /// The agent cursor for `style`, at scale 1.
    /// - `two`: the mark (both pointers, uncut) at `twoUnit` pt per unit; `CursorLayer` cuts and colors it.
    /// - `classic`: a rounded arrow in an 18 pt box whose rounded tip sits ~4 pt up-left of the hotspot.
    /// - `arrow`: a classic system-like pointer with its tip on the hotspot.
    /// - `dot`: a 14 pt disc centered on the hotspot.
    public static func cursorPath(_ style: OverlayConfig.CursorStyle = .classic) -> CGPath {
        switch style {
        case .two:
            let p = CGMutablePath()
            p.addPath(pointer)
            p.addPath(pointer, transform: CGAffineTransform(translationX: markOffset, y: markOffset))
            var t = CGAffineTransform(scaleX: twoUnit, y: twoUnit)
            return p.copy(using: &t)!
        case .classic:
            // Sharp corner positions in a unit box, with the radius that rounds each one.
            let corners: [(CGFloat, CGFloat, CGFloat)] = [(-0.066, -0.070, 0.116), (1.156, 0.354, 0.121),
                                                          (0.593, 0.621, 0.012), (0.337, 1.210, 0.115)]
            return rounded(corners.map { (CGPoint(x: $0.0 * 18 - 4.5, y: $0.1 * 18 - 4.5), $0.2 * 18) })
        case .arrow:
            let pts: [(CGPoint, CGFloat)] = [(CGPoint(x: 0, y: 0), 1.2), (CGPoint(x: 0, y: 19), 1.5),
                                             (CGPoint(x: 5, y: 14.6), 0.6), (CGPoint(x: 8.6, y: 21.6), 1),
                                             (CGPoint(x: 11.6, y: 20.3), 1), (CGPoint(x: 8.2, y: 13.5), 0.6),
                                             (CGPoint(x: 14.2, y: 13.5), 1.5)]
            return rounded(pts)
        case .dot:
            return CGPath(ellipseIn: CGRect(x: -7, y: -7, width: 14, height: 14), transform: nil)
        }
    }

    /// Closed polygon through `corners`, each rounded with an arc of the given radius.
    static func rounded(_ corners: [(CGPoint, CGFloat)]) -> CGPath {
        let p = CGMutablePath(), n = corners.count
        p.move(to: mid(corners[n - 1].0, corners[0].0))
        for i in 0..<n {
            p.addArc(tangent1End: corners[i].0, tangent2End: corners[(i + 1) % n].0, radius: corners[i].1)
        }
        p.closeSubpath()
        return p
    }

    /// The `classic` fill in light and dark appearance: a warm graphite at 36 %.
    public static func autoFill(dark: Bool) -> RGBA {
        dark ? RGBA(r: 148 / 255, g: 148 / 255, b: 136 / 255, a: 0.36) : RGBA(r: 50 / 255, g: 50 / 255, b: 39 / 255, a: 0.36)
    }

    /// Darkness of the fog halo by distance from the hotspot (pt) at fogOpacity 0.3 and
    /// fogRadius 21. Scaled by both settings.
    static let fogProfile: [(r: CGFloat, a: CGFloat)] = [(0, 0.30), (6, 0.285), (10, 0.26), (14, 0.228), (18, 0.185),
                                                          (22, 0.137), (26, 0.10), (30, 0.063), (34, 0.035), (38, 0.016), (42, 0)]

    /// The fog halo as an image `2 · 2 · radius` pt square (the profile reaches 2 × radius).
    public static func fog(radius: Double, opacity: Double, scale: CGFloat) -> CGImage? {
        let side = CGFloat(radius) * 4, px = max(1, Int((side * scale).rounded()))
        guard radius > 0, opacity > 0,
              let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let k = CGFloat(opacity) / 0.3
        let colors = fogProfile.map { CGColor(gray: 0, alpha: min(1, $0.a * k)) } as CFArray
        let locs = fogProfile.map { $0.r / 42 }
        guard let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: locs) else { return nil }
        let c = CGPoint(x: CGFloat(px) / 2, y: CGFloat(px) / 2)
        ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: CGFloat(px) / 2, options: [])
        return ctx.makeImage()
    }

    public static let lensFrameCount = 45
    /// Square side of a ripple frame in points.
    public static let lensSize: CGFloat = 84

    /// Procedural click ripple: a thin ring that closes in on the point, lands with a soft dot, then lets
    /// a ripple go. `t` in [0, 1]. Returns ring (radius, alpha, lineWidth) triples plus the dot alpha.
    public static func lensRings(_ t: Double) -> (rings: [(r: Double, a: Double, w: Double)], dot: Double) {
        func easeOut(_ x: Double) -> Double { 1 - pow(1 - min(max(x, 0), 1), 3) }
        var rings: [(Double, Double, Double)] = []
        let c = t / 0.42
        if c <= 1 { rings.append((30 - 20 * easeOut(c), min(1, c * 2.2), 2)) }
        let r = (t - 0.36) / 0.64
        if r >= 0 && r <= 1 { rings.append((10 + 28 * easeOut(r), 0.9 * pow(1 - r, 1.6), 2 - 0.8 * r)) }
        let dotIn = (t - 0.3) / 0.12, dotOut = (t - 0.6) / 0.4
        let dot = dotIn < 0 ? 0 : dotOut < 0 ? min(1, dotIn) : max(0, 1 - dotOut)
        return (rings, dot)
    }

    /// Renders the 45 ripple frames at `scale` in `color` (sRGB components).
    public static func lensFrames(color: RGBA, scale: CGFloat) -> [CGImage] {
        let px = Int(lensSize * scale)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        return (0..<lensFrameCount).compactMap { i in
            guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.scaleBy(x: scale, y: scale)
            let c = lensSize / 2
            let (rings, dot) = lensRings(Double(i) / Double(lensFrameCount - 1))
            for ring in rings {
                let rect = CGRect(x: c - ring.r, y: c - ring.r, width: 2 * ring.r, height: 2 * ring.r)
                ctx.setFillColor(color.alpha(0.07 * ring.a).cgColor)
                ctx.fillEllipse(in: rect)
                ctx.setLineWidth(ring.w + 1.5)
                ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.55 * ring.a))
                ctx.strokeEllipse(in: rect)
                ctx.setLineWidth(ring.w)
                ctx.setStrokeColor(color.alpha(ring.a).cgColor)
                ctx.strokeEllipse(in: rect)
            }
            if dot > 0 {
                let r = 2.5
                ctx.setFillColor(color.alpha(dot).cgColor)
                ctx.fillEllipse(in: CGRect(x: c - r, y: c - r, width: 2 * r, height: 2 * r))
            }
            return ctx.makeImage()
        }
    }

    private static func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
}

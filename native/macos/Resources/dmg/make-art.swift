// The DMG window's background (600×400 pt at 2x): a field of pointers all aiming at Applications, and the agent's mark
// between the two icons. Laid out for Amore's DMG window: 100 pt icons centred at (150, 174) and (450, 174).
// Run from native/macos: swift Resources/dmg/make-art.swift
import AppKit

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let res = here.deletingLastPathComponent()
CTFontManagerRegisterFontsForURL(res.appendingPathComponent("fonts/GeistMono-Variable.ttf") as CFURL, .process, nil)

let W: CGFloat = 600, H: CGFloat = 400, scale: CGFloat = 2
let app = CGPoint(x: 150, y: 174), apps = CGPoint(x: 450, y: 174)
func hex(_ s: String, _ a: CGFloat = 1) -> CGColor {
    let n = Int(s.dropFirst(), radix: 16)!
    return CGColor(srgbRed: CGFloat(n >> 16 & 255) / 255, green: CGFloat(n >> 8 & 255) / 255, blue: CGFloat(n & 255) / 255, alpha: a)
}
let ink = hex("#0a0a0a"), grey = hex("#d9d9d9"), violet = hex("#5b2dd6"), tint = hex("#c7b8f2"), lime = hex("#9dff3a")

/// The brand pointer: ~21-unit box, tip at (1.2, 1.4), y down.
let pointer: CGPath = {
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
let natural = atan2(1.4 - 9.4, 1.2 - 9.4)  // body centre → tip

func drawPointer(_ g: CGContext, at c: CGPoint, angle: CGFloat, size: CGFloat, fill: CGColor, knockout: CGColor = .white) {
    g.saveGState()
    g.translateBy(x: c.x, y: c.y)
    g.rotate(by: angle - natural)
    g.scaleBy(x: size / 21, y: size / 21)
    g.translateBy(x: -9.4, y: -9.4)
    g.setLineJoin(.round)
    g.addPath(pointer); g.setLineWidth(3); g.setStrokeColor(knockout); g.strokePath()
    g.addPath(pointer); g.setFillColor(fill); g.fillPath()
    g.restoreGState()
}

func background() -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W * scale), pixelsHigh: Int(H * scale), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: W, height: H)  // 144 dpi: Finder shows it at 600×400 pt
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let g = ctx.cgContext
    g.translateBy(x: 0, y: H); g.scaleBy(x: 1, y: -1)  // y down, like the layout coordinates
    g.setFillColor(.white); g.fill(CGRect(x: 0, y: 0, width: W, height: H))

    let agent = CGPoint(x: 300, y: 166)
    // The field: every pointer aims at Applications. Clear of the icons, their labels, the agent and the caption.
    let step: CGFloat = 20
    var y: CGFloat = 14
    while y < H - 8 {
        var x: CGFloat = 14
        while x < W - 8 {
            let p = CGPoint(x: x, y: y)
            let nearIcon = [app, apps].contains { (c: CGPoint) -> Bool in
                let dx: CGFloat = (p.x - c.x) / 74, dy: CGFloat = (p.y - c.y - 14) / 80
                return dx * dx + dy * dy < 1  // an oval around the icon and its label
            }
            let nearAgent = hypot(agent.x - p.x, agent.y - p.y) < 18
            let caption: Bool = p.y > 300 && p.y < 352 && abs(p.x - W / 2) < 200
            if !nearIcon && !nearAgent && !caption {
                let dA = hypot(agent.x - p.x, agent.y - p.y)
                let lens = exp(-(dA * dA) / (2 * 34 * 34))
                let color = lens > 0.55 ? violet : lens > 0.18 ? tint : grey
                drawPointer(g, at: p, angle: atan2(apps.y - p.y, apps.x - p.x), size: 7 + 5 * lens, fill: color)
            }
            x += step
        }
        y += step
    }
    // The agent's mark, heading for Applications.
    let dir: CGFloat = 0
    // the mark: the lime trailing pointer sits straight behind the violet one
    drawPointer(g, at: CGPoint(x: agent.x - 13 * cos(dir), y: agent.y - 13 * sin(dir)), angle: dir, size: 22, fill: lime)
    drawPointer(g, at: agent, angle: dir, size: 24, fill: violet)
    // Caption.
    let caption = NSMutableAttributedString(string: "Drag Other Mouse to Applications.", attributes: [
        .font: NSFont(name: "Geist Mono", size: 11) ?? .monospacedSystemFont(ofSize: 11, weight: .regular),
        .foregroundColor: NSColor(white: 0.45, alpha: 1)])
    let cs = caption.size()
    g.saveGState(); g.translateBy(x: (W - cs.width) / 2, y: 330); g.scaleBy(x: 1, y: -1)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: false)
    caption.draw(at: .zero)
    g.restoreGState()
    return rep
}

try background().representation(using: .png, properties: [:])!.write(to: here.appendingPathComponent("background.png"))
print("wrote background.png")

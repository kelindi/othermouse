import AppKit
import SwiftUI
import TCUOverlay

/// The welcome page's hero, after the website's, scaled to the window: "othermouse"
/// spelled in small pointers over a grid of grey ones. Every pointer aims at a blend of the nearest mice: yours (while
/// it is over the window) and a violet agent mouse that wanders and now and then clicks a letter, which scatters and
/// springs back. Pointers near the agent take its colour. Clicking sends a wave. Reduce Motion: a still frame.
struct WelcomeField: View {
    let still: Bool
    @State private var sim = FieldSim()
    @State private var hover: CGPoint?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: still)) { tl in
            Canvas { ctx, size in
                sim.frame(now: tl.date.timeIntervalSinceReferenceDate, size: size, dark: scheme == .dark,
                          you: hover, still: still)
                ctx.withCGContext { sim.draw($0) }
            }
        }
        .onContinuousHover { phase in
            if case .active(let p) = phase { hover = p } else { hover = nil }
        }
        .onTapGesture { p in sim.click(at: p, byAgent: false) }
        .accessibilityHidden(true)
    }
}

/// The simulation. A plain class held in `@State`: the Canvas closure advances it once per drawn frame.
final class FieldSim {
    private struct Needle {
        var home: CGPoint, p: CGPoint, v = CGVector.zero
        var ang: CGFloat, spin: CGFloat = 0
        let title: Bool, letter: Int, base: CGFloat
        var kicked = false
    }
    private struct Wave { let at: CGPoint, t0: Double, agent: Bool }
    private enum Ink: Int { case ink, grey, violet, tint, lime }

    private var needles: [Needle] = []
    private var letters: [CGPoint] = []
    private var waves: [Wave] = []
    private var size = CGSize.zero
    private var dark = false
    private var last = 0.0
    private var you: CGPoint?
    // the agent mouse: a damped spring toward a waypoint
    private var agent = CGPoint.zero, agentV = CGVector.zero, target = CGPoint.zero
    private var targetLetter = -1, nextMove = 0.0, actingUntil = 0.0

    static let titleText = "othermouse"
    /// Where the tagline sits, as a fraction of the height (the view puts its text there; needles keep clear of it).
    static let taglineY: CGFloat = 0.66

    // MARK: frame

    func frame(now: Double, size: CGSize, dark: Bool, you: CGPoint?, still: Bool) {
        if size != self.size || dark != self.dark {
            self.dark = dark
            sprites.removeAll()
            if size != self.size { self.size = size; layout() }
        }
        let dt = last == 0 ? 1 / 60 : min(0.04, max(0.001, now - last))
        last = now
        self.you = you
        if still { return }
        moveAgent(now: now, dt: dt)
        waves.removeAll { now - $0.t0 > 1.3 }

        let kK: CGFloat = 46, kC: CGFloat = 2 * sqrt(46) * 0.38
        for i in needles.indices {
            var n = needles[i]
            if n.kicked {
                n.v.dx += (kK * (n.home.x - n.p.x) - kC * n.v.dx) * dt
                n.v.dy += (kK * (n.home.y - n.p.y) - kC * n.v.dy) * dt
                n.p.x += n.v.dx * dt
                n.p.y += n.v.dy * dt
                n.spin *= exp(-2.6 * dt)
                if abs(n.p.x - n.home.x) < 0.4, abs(n.p.y - n.home.y) < 0.4, abs(n.v.dx) + abs(n.v.dy) < 10 {
                    n.p = n.home; n.v = .zero; n.spin = 0; n.kicked = false
                }
            }
            // aim: weighted blend of the poles, near needles snap, far ones swing lazily
            var dx: CGFloat = 0, dy: CGFloat = 0
            var d = CGFloat.infinity
            for pole in poles {
                let ux = pole.x - n.p.x, uy = pole.y - n.p.y
                let dd = max(1, hypot(ux, uy))
                let w = 1 / (dd * dd + 600)
                dx += ux / dd * w
                dy += uy / dd * w
                d = min(d, dd)
            }
            if dx != 0 || dy != 0 {
                let rate = 3.5 + 24 * exp(-d / 160)
                n.ang += shortest(atan2(dy, dx) - n.ang) * (1 - exp(-rate * dt))
            }
            needles[i] = n
        }
    }

    private var poles: [CGPoint] { [agent] + (you.map { [$0] } ?? []) }

    private func moveAgent(now: Double, dt: Double) {
        if now >= nextMove {
            if Bool.random(), !letters.isEmpty {
                targetLetter = Int.random(in: 0..<letters.count)
                target = letters[targetLetter]
            } else {
                targetLetter = -1
                target = CGPoint(x: .random(in: 0.12...0.88) * size.width, y: .random(in: 0.08...0.92) * size.height)
            }
            nextMove = now + .random(in: 1.6...2.8)
        }
        // critically damped, a touch under, so it eases in like a hand
        let k: CGFloat = 26, c = 2 * sqrt(k) * 0.9
        agentV.dx += (k * (target.x - agent.x) - c * agentV.dx) * dt
        agentV.dy += (k * (target.y - agent.y) - c * agentV.dy) * dt
        agent.x += agentV.dx * dt
        agent.y += agentV.dy * dt
        if targetLetter >= 0, hypot(target.x - agent.x, target.y - agent.y) < 2.5, hypot(agentV.dx, agentV.dy) < 30 {
            click(at: agent, byAgent: true)
            actingUntil = now + 0.45
            targetLetter = -1
        }
    }

    func click(at p: CGPoint, byAgent: Bool) {
        waves.append(Wave(at: p, t0: last, agent: byAgent))
        if waves.count > 5 { waves.removeFirst() }
        // the nearest title needle within 10 pt picks the letter to scatter
        var best = -1, bd: CGFloat = 100
        for (i, n) in needles.enumerated() where n.title {
            let dd = pow(n.home.x - p.x, 2) + pow(n.home.y - p.y, 2)
            if dd < bd { bd = dd; best = i }
        }
        guard best >= 0 else { return }
        let L = needles[best].letter, c = letters[L]
        for i in needles.indices where needles[i].letter == L {
            let dx = needles[i].p.x - c.x, dy = needles[i].p.y - c.y, d = max(1, hypot(dx, dy))
            let sp = CGFloat.random(in: 140...380)
            needles[i].v.dx += dx / d * sp + .random(in: -60...60)
            needles[i].v.dy += dy / d * sp - .random(in: 0...90)
            needles[i].spin = .random(in: -1...1) * .pi
            needles[i].kicked = true
        }
    }

    // MARK: layout: sample the title into needles, lay the ground grid around it

    private func layout() {
        let W = size.width, H = size.height
        guard W > 10, H > 10 else { needles = []; return }
        let font = NSFont(name: "TimesNewRomanPS-BoldMT", size: 100) ?? .boldSystemFont(ofSize: 100)
        func line(_ fs: CGFloat) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: Self.titleText, attributes: [
                .font: NSFont(descriptor: font.fontDescriptor, size: fs) ?? font, .kern: -0.045 * fs,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true]))
        }
        let fs = min(W - 24, 640) / CTLineGetTypographicBounds(line(100), nil, nil, nil) * 100
        let ln = line(fs)
        let tw = CTLineGetTypographicBounds(ln, nil, nil, nil)
        let th = ceil(fs * 0.8)
        let ox = (W - tw) / 2, oy = H * 0.42 - th / 2

        // rasterise the title (y down: row 0 is the top)
        let mw = Int(ceil(tw)), mh = Int(th)
        var mask = [UInt8](repeating: 0, count: mw * mh)
        mask.withUnsafeMutableBytes { buf in
            guard let g = CGContext(data: buf.baseAddress, width: mw, height: mh, bitsPerComponent: 8, bytesPerRow: mw,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            g.setFillColor(gray: 1, alpha: 1)
            g.textPosition = CGPoint(x: 0, y: th - fs * 0.72)  // baseline, measured from the bottom
            CTLineDraw(ln, g)
        }
        // CGContext rows run top to bottom in memory with a y-up CTM, so row r is y = r from the top
        let inMask = { (x: CGFloat, y: CGFloat) -> Bool in
            let ix = Int(x.rounded()), iy = Int(y.rounded())
            return ix >= 0 && iy >= 0 && ix < mw && iy < mh && mask[iy * mw + ix] > 110
        }
        // letter x ranges, so a click finds its letter
        let chars = Array(Self.titleText.utf16)
        let edges = (0...chars.count).map { CGFloat(CTLineGetOffsetForStringIndex(ln, $0, nil)) }
        let letterAt = { (x: CGFloat) -> Int in
            (0..<chars.count).first { x < edges[$0 + 1] } ?? chars.count - 1
        }

        var out: [Needle] = []
        let tStep = max(3.6, min(6, fs / 26)), rowH = tStep * 0.87
        var row = 0
        var y = rowH / 2
        while y < CGFloat(mh) {
            var x = CGFloat(row % 2) * tStep / 2
            while x < CGFloat(mw) {
                if inMask(x, y) {
                    let p = CGPoint(x: ox + x, y: oy + y)
                    out.append(Needle(home: p, p: p, ang: natural, title: true, letter: letterAt(x), base: tStep * 1.6))
                }
                x += tStep
            }
            row += 1
            y += rowH
        }
        var sums = [CGPoint](repeating: .zero, count: chars.count), counts = [CGFloat](repeating: 0, count: chars.count)
        for n in out { sums[n.letter].x += n.home.x; sums[n.letter].y += n.home.y; counts[n.letter] += 1 }
        letters = sums.indices.map { counts[$0] > 0 ? CGPoint(x: sums[$0].x / counts[$0], y: sums[$0].y / counts[$0]) : .zero }

        // the ground, clear of the title (dilated) and the tagline band
        let step: CGFloat = 22
        let cols = Int(W / step), rows = Int(H / step)
        let gx0 = (W - CGFloat(cols - 1) * step) / 2, gy0 = (H - CGFloat(rows - 1) * step) / 2
        let tag = Self.taglineY * H
        for r in 0..<rows {
            for c in 0..<cols {
                let gx = gx0 + CGFloat(c) * step, gy = gy0 + CGFloat(r) * step
                if abs(gy - tag) < 16, abs(gx - W / 2) < 150 { continue }
                let near = [-10, 0, 10].contains { dx in [-10, 0, 10].contains { dy in inMask(gx - ox + CGFloat(dx), gy - oy + CGFloat(dy)) } }
                if near { continue }
                let p = CGPoint(x: gx, y: gy)
                out.append(Needle(home: p, p: p, ang: natural + .random(in: -0.25...0.25), title: false, letter: -1, base: 7.5))
            }
        }
        needles = out
        agent = CGPoint(x: W * 0.78, y: H * 0.84)
        target = agent
    }

    // MARK: draw

    func draw(_ g: CGContext) {
        let violet = Brand.violet.cgColor
        let now = last
        for n in needles {
            var size = n.base, ink: Ink = n.title ? .ink : .grey
            let dA = hypot(agent.x - n.p.x, agent.y - n.p.y)
            let dY = you.map { hypot($0.x - n.p.x, $0.y - n.p.y) } ?? .infinity
            let theirs = dA < dY * 0.85
            let d = min(dA, dY)
            if n.title {
                if theirs, dA < 90 { ink = .violet }
                size *= 1 + 0.3 * exp(-(d * d) / (2 * 45 * 45))
            } else {
                let lens = exp(-(d * d) / (2 * 55 * 55))
                size *= 1 + 0.9 * lens
                if lens > 0.3 { ink = theirs ? .violet : .ink } else if theirs, dA < 120 { ink = .tint }
            }
            var spin = n.spin
            for w in waves {
                let r = CGFloat(now - w.t0) * 520
                let dd = hypot(n.p.x - w.at.x, n.p.y - w.at.y)
                let band = exp(-pow((dd - r) / 26, 2)) * max(0, 1 - r / 700)
                guard band > 0.02 else { continue }
                spin += band * .pi
                size *= 1 + 0.5 * band
                if band > 0.4 { ink = w.agent ? .violet : (n.title ? .ink : .lime) }
            }
            let px = max(4, Int(size.rounded()))
            let turns = (n.ang + spin) / (2 * .pi)
            let idx = (Int(((turns - floor(turns)) * CGFloat(Self.angles)).rounded()) % Self.angles + Self.angles) % Self.angles
            let img = sprite(ink, px, idx)
            let cell = CGFloat(img.width) / 2
            g.draw(img, in: CGRect(x: n.p.x - cell / 2, y: n.p.y - cell / 2, width: cell, height: cell))
        }
        // the agent's own pointer: the mark, tip on the pole; its trail shows what it is doing
        g.saveGState()
        g.translateBy(x: agent.x, y: agent.y)
        g.scaleBy(x: 0.95, y: 0.95)
        let paper = (dark ? Brand.paperDark : Brand.paper).cgColor
        g.setShadow(offset: CGSize(width: 0, height: 1), blur: 3, color: CGColor(gray: 0, alpha: 0.25))
        g.addPath(Artwork.pointer.copy(strokingWithWidth: 3.6, lineCap: .round, lineJoin: .round, miterLimit: 10))
        g.addPath(Artwork.pointer)
        g.setFillColor(paper)
        g.fillPath()
        g.setShadow(offset: .zero, blur: 0)
        Brand.drawMark(g, front: violet, trail: (now < actingUntil ? (dark ? Brand.lightFG : Brand.ink) : Brand.lime).cgColor)
        g.restoreGState()
    }

    // MARK: sprites: one pointer per (colour, size, angle), pre-rendered at 2x

    private static let angles = 64
    /// The pointer's own direction: from its body's centre to its tip.
    private let natural = atan2(1.4 - 9.4, 1.2 - 9.4)
    private var sprites: [Int: CGImage] = [:]

    private func color(_ ink: Ink) -> CGColor {
        switch ink {
        case .ink: (dark ? RGBA(hex: "#ececec")! : Brand.ink).cgColor
        case .grey: RGBA(hex: dark ? "#3c3c3c" : "#d2d2d2")!.cgColor
        case .violet: Brand.violet.cgColor
        case .tint: RGBA(hex: dark ? "#3b2a6e" : "#bba7ee")!.cgColor
        case .lime: RGBA(hex: "#7fe01f")!.cgColor
        }
    }

    private func sprite(_ ink: Ink, _ px: Int, _ idx: Int) -> CGImage {
        let key = (ink.rawValue * 64 + px) * Self.angles + idx
        if let s = sprites[key] { return s }
        let cell = Int(ceil(CGFloat(px) * 1.5)) + 4, side = cell * 2
        let g = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // Drawn y-down-as-if: the Canvas context is flipped, so an unflipped sprite comes out upright.
        g.scaleBy(x: 2, y: 2)
        g.translateBy(x: CGFloat(cell) / 2, y: CGFloat(cell) / 2)
        g.rotate(by: CGFloat(idx) / CGFloat(Self.angles) * 2 * .pi - natural)
        g.scaleBy(x: CGFloat(px) / 21, y: CGFloat(px) / 21)
        g.translateBy(x: -9.4, y: -9.4)
        g.setLineJoin(.round)
        g.addPath(Artwork.pointer)
        g.setLineWidth(3)
        g.setStrokeColor((dark ? Brand.paperDark : Brand.paper).cgColor)  // knockout, so packed pointers read apart
        g.strokePath()
        g.addPath(Artwork.pointer)
        g.setFillColor(color(ink))
        g.fillPath()
        let img = g.makeImage()!
        sprites[key] = img
        return img
    }
}

private func shortest(_ d: CGFloat) -> CGFloat {
    let t = 2 * CGFloat.pi
    return ((d + .pi).truncatingRemainder(dividingBy: t) + t).truncatingRemainder(dividingBy: t) - .pi
}

import CoreGraphics
import Foundation

/// Damped spring from 0 to 1 in SwiftUI's terms (`response` = undamped period, `dampingFraction` = ζ).
/// Closed form, so a frame is a pure function of time and no integration error builds up. The cursor uses
/// damping 0.9 with a distance-scaled response (`Glide.response`).
public struct Spring: Sendable, Equatable {
    public var response: Double
    public var dampingFraction: Double
    /// Initial velocity in progress units per second (carried over when a move is retargeted).
    public var initialVelocity: Double

    public init(response: Double = 0.35, dampingFraction: Double = 0.9, initialVelocity: Double = 0) {
        self.response = response; self.dampingFraction = dampingFraction; self.initialVelocity = initialVelocity
    }

    var omega: Double { 2 * .pi / response }

    /// Progress at `t` seconds: 0 at t = 0, settles at 1. Underdamped for ζ < 1 (a small overshoot).
    public func value(at t: Double) -> Double {
        guard t > 0 else { return 0 }
        let w = omega, z = dampingFraction, decay = exp(-z * w * t)
        if z < 1 {
            let wd = w * (1 - z * z).squareRoot()
            return 1 + decay * (-cos(wd * t) + (initialVelocity - z * w) / wd * sin(wd * t))
        }
        // Critically damped (ζ ≥ 1 treated as 1).
        return 1 + decay * (-1 + (initialVelocity - w) * t)
    }

    /// d(progress)/dt at `t`.
    public func velocity(at t: Double) -> Double {
        let h = 1e-4
        return (value(at: t + h) - value(at: max(0, t - h))) / (t > h ? 2 * h : t + h)
    }

    /// First time the spring stays within `epsilon` of 1 (sampled at 1 ms).
    public func settleTime(epsilon: Double = 0.001) -> Double {
        var last = 0.0
        var t = 0.0
        while t < 5 {
            if abs(1 - value(at: t)) > epsilon { last = t }
            t += 0.001
        }
        return last + 0.001
    }
}

/// Cubic Bézier in screen points (top-left origin).
public struct Bezier: Sendable, Equatable {
    public var p0, p1, p2, p3: CGPoint
    public init(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint) {
        self.p0 = p0; self.p1 = p1; self.p2 = p2; self.p3 = p3
    }

    /// Valid for t outside [0, 1] too, so the spring's overshoot continues along the end tangent.
    public func point(at t: Double) -> CGPoint {
        if t > 1 { return p3 + (p3 - p2) * (3 * (t - 1)) }
        let u = 1 - t
        let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
        return CGPoint(x: a * p0.x + b * p1.x + c * p2.x + d * p3.x,
                       y: a * p0.y + b * p1.y + c * p2.y + d * p3.y)
    }

    /// A hand-like arc from `start` to `end` (handles at 0.42 and 0.15 of the way, the second bowed
    /// 0.58 as far; straight under 10 pt).
    /// Both handles bow to the same side by `arc` × distance (capped at 220 pt): upward on screen (left for
    /// vertical moves), or the other way when that would leave `bounds` (inset 20 pt). When the cursor is
    /// already moving, the first handle follows the current velocity so a retarget stays smooth.
    public static func arc(from start: CGPoint, to end: CGPoint, velocity: CGVector = .zero,
                           arc: Double = 0.28, bounds: CGRect? = nil) -> Bezier {
        let d = end - start
        let dist = (d.x * d.x + d.y * d.y).squareRoot()
        guard dist > 10 else { return Bezier(start, start + d * 0.42, end - d * 0.15, end) }
        var n = CGPoint(x: d.y / dist, y: -d.x / dist)          // a unit normal
        if n.y > 0 || (abs(n.y) < 1e-6 && n.x > 0) { n = n * -1 } // bow upward (or left)
        let bow = min(dist * CGFloat(arc), 220)
        func make(_ n: CGPoint) -> Bezier {
            var p1 = start + d * 0.42 + n * bow
            let p2 = end - d * 0.15 + n * (bow * 0.58)
            let speed = (velocity.dx * velocity.dx + velocity.dy * velocity.dy).squareRoot()
            if speed > 1 {
                let reach = min(speed * 0.08, dist * 0.5)
                p1 = start + CGPoint(x: velocity.dx / speed * reach, y: velocity.dy / speed * reach)
            }
            return Bezier(start, p1, p2, end)
        }
        let path = make(n)
        if let bounds, !bounds.insetBy(dx: 20, dy: 20).contains(path.point(at: 0.5)) { return make(n * -1) }
        return path
    }
}

/// The cursor's shape while it moves: it turns toward where it is going and stretches along its
/// velocity (rotation ≤ 76°, stretch 0.38, squash 0.18).
public struct CursorPose: Sendable, Equatable {
    /// Rotation in radians, positive = clockwise on screen.
    public var rotation: Double
    /// Scale along the direction of motion (≥ 1).
    public var stretch: Double
    /// Scale across the direction of motion (≤ 1).
    public var squash: Double
    /// Direction of motion in radians (screen coordinates).
    public var direction: Double

    public static let rest = CursorPose(rotation: 0, stretch: 1, squash: 1, direction: 0)
    public static let maxRotation = 76 * Double.pi / 180
    /// The arrow points up-left at rest.
    public static let restHeading = -3 * Double.pi / 4

    /// Pose for velocity `v` (pt/s). `rotate`/`stretch` switch the two effects off.
    public static func forVelocity(_ v: CGVector, rotate: Bool = true, stretch: Bool = true) -> CursorPose {
        let speed = Double((v.dx * v.dx + v.dy * v.dy).squareRoot())
        let dir = atan2(Double(v.dy), Double(v.dx))
        var turn = remainder(dir - restHeading, 2 * .pi)
        turn = max(-maxRotation, min(maxRotation, turn)) * min(1, speed / 500)
        let f = min(speed / 2500, 1)
        return CursorPose(rotation: rotate ? turn : 0, stretch: stretch ? 1 + 0.38 * f : 1,
                          squash: stretch ? 1 - 0.18 * f : 1, direction: dir)
    }

    /// The affine transform for a layer whose anchor is the hotspot (y-down screen space).
    public var transform: CGAffineTransform {
        let r = CGFloat(direction)
        return CGAffineTransform(rotationAngle: CGFloat(rotation))
            .concatenating(CGAffineTransform(rotationAngle: -r))
            .concatenating(CGAffineTransform(scaleX: CGFloat(stretch), y: CGFloat(squash)))
            .concatenating(CGAffineTransform(rotationAngle: r))
    }
}

extension CursorPose {
    /// One frame of easing toward `goal` (response ~0.08 s), so turning never snaps.
    public func easing(toward goal: CursorPose, dt: Double) -> CursorPose {
        let k = 1 - exp(-dt / 0.08)
        return CursorPose(rotation: rotation + (goal.rotation - rotation) * k, stretch: stretch + (goal.stretch - stretch) * k,
                          squash: squash + (goal.squash - squash) * k,
                          direction: goal.stretch > 1.001 ? goal.direction : direction)
    }

    public var isRelaxed: Bool { abs(rotation) <= 0.002 && abs(stretch - 1) <= 0.002 }
}

/// One glide of the agent cursor: a Bézier driven by a spring, sampled per frame.
public struct Glide: Sendable {
    public var path: Bezier
    public var spring: Spring
    public var start: Double

    /// Spring response for a move of `distance` pt: longer moves take longer (clamped to
    /// 0.12…2.2 s); `speed` > 1 is faster.
    public static func response(distance: Double, speed: Double = 1) -> Double {
        min(max(0.9 * (0.28 + 0.12 * log2(1 + distance / 100)) / max(speed, 0.05), 0.12), 2.2)
    }

    /// Starts a glide at time `now` from `from` (moving at `velocity`, pt/s) to `to`.
    public init(from: CGPoint, to: CGPoint, velocity: CGVector = .zero, now: Double,
                config: OverlayConfig.Motion = .init(), bounds: CGRect? = nil) {
        path = Bezier.arc(from: from, to: to, velocity: velocity, arc: config.arc, bounds: bounds)
        let d = to - from
        let len = max(1, Double((d.x * d.x + d.y * d.y).squareRoot()))
        let speed = Double((velocity.dx * velocity.dx + velocity.dy * velocity.dy).squareRoot())
        spring = Spring(response: Self.response(distance: len, speed: config.speed), dampingFraction: config.damping,
                        initialVelocity: min(speed / len, 8))
        self.start = now
    }

    public func position(at now: Double) -> CGPoint { path.point(at: spring.value(at: now - start)) }

    /// "Close enough" to fire the action: 99.5 % of the way, or within 3.157 pt.
    public func arrived(at now: Double) -> Bool {
        let p = position(at: now), d = p - path.p3
        return spring.value(at: now - start) >= 0.995 || (d.x * d.x + d.y * d.y).squareRoot() <= 3.157
    }

    public func finished(at now: Double) -> Bool {
        let t = now - start
        return abs(1 - spring.value(at: t)) < 0.0005 && abs(spring.velocity(at: t)) < 0.01
    }
}

extension CGPoint {
    static func + (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }
    static func - (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x - b.x, y: a.y - b.y) }
    static func * (a: CGPoint, k: CGFloat) -> CGPoint { CGPoint(x: a.x * k, y: a.y * k) }
}

extension Glide {
    /// A zero-length glide at the end point, used to keep the frame loop alive while the pose relaxes.
    func settled() -> Glide {
        var g = self
        g.path = Bezier(path.p3, path.p3, path.p3, path.p3)
        return g
    }
}

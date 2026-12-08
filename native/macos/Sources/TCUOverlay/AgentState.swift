import Foundation
import TCUProtocol

/// What the agent is doing, as the `two` cursor's trailing pointer and the menu-bar glyph show it.
public enum AgentState: String, Sendable, CaseIterable {
    case acting      // willAct … didAct (+ a short hold so a quick click still reads)
    case observing   // reading state / screenshots, idle in a session
    case waiting     // Other Mouse needs something from the user (the permissions window)
    case error       // an action was refused or failed; shown `errorHold` s, then back
    case paused      // the user stopped the agents (Pause)

    /// Short user-facing name (status item tooltip, Settings legend and preview).
    public var title: String {
        switch self {
        case .acting: "Acting"
        case .observing: "Reading"
        case .waiting: "Waiting for you"
        case .error: "Error"
        case .paused: "Stopped"
        }
    }
}

/// The trailing pointer: filled with a color, or hollow (paused).
public enum TrailPaint: Equatable, Sendable {
    case solid(RGBA)
    case hollow
}

/// Agent state from activity events. A pure value with explicit time so it is unit-testable.
public struct AgentStateMachine: Equatable, Sendable {
    public static let errorHold = 1.2
    public static let actingHold = 0.35
    public private(set) var base = AgentState.observing
    /// The conversation of the latest event that named one.
    public private(set) var session: String?
    private var errorUntil = -Double.infinity
    private var actingUntil = -Double.infinity

    public init() {}

    public mutating func apply(_ event: AgentActivityEvent, at now: Double) {
        switch event {
        case .sessionStarted(let app), .observed(let app):
            note(app); base = .observing
        case .willAct(let app, _, _, _):
            note(app); base = .acting
        case .didAct(let app, _, _):
            note(app); base = .observing; actingUntil = now + Self.actingHold
        case .actionFailed(let app, _):
            note(app)
            errorUntil = now + Self.errorHold
            actingUntil = -.infinity
            if base == .acting { base = .observing }
        case .stoppedByUser:
            base = .paused; actingUntil = -.infinity
        case .sessionEnded, .turnEnded:
            break
        }
    }

    private mutating func note(_ app: AppRef) { if let s = app.session { session = s } }

    public func state(at now: Double) -> AgentState {
        if now < errorUntil { return .error }
        if now < actingUntil { return .acting }
        return base
    }

    /// When `state(at:)` may next change by itself (an error or acting hold running out), if ever.
    public func nextChange(after now: Double) -> Double? {
        [errorUntil, actingUntil].filter { $0 > now }.min()
    }
}

extension OverlayConfig {
    /// Stable per-conversation colors for `cursor.trail: "session"`: kept clear of the state colors (lime, amber,
    /// scarlet) and the violet front pointer.
    public static let sessionPalette: [RGBA] = ["#0a0a0a", "#2f6bff", "#00b3c7", "#ff4fa3", "#00a36c", "#8a5a2b"].map { RGBA(hex: $0)! }

    /// FNV-1a of the conversation id (stable across launches, unlike `Hasher`).
    public static func sessionColor(_ id: String?) -> RGBA? {
        guard let id else { return nil }
        let h = id.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        return sessionPalette[Int(h % UInt32(sessionPalette.count))]
    }

    /// The trailing pointer for `state`. Paused is hollow in every mode (a shape, not a color, so it never
    /// collides with a session color). `session`: the conversation's color while acting/observing, the state
    /// colors for waiting/error. `ink`: the acting color always. `fixed`: `trailColor`, except waiting / error / paused
    /// while `trailStates` is on.
    public func trailPaint(_ state: AgentState, session: String?) -> TrailPaint {
        let k = cursor.trailColors
        switch (cursor.trail, state) {
        case (.fixed, .acting), (.fixed, .observing): return .solid(cursor.trailColor)
        case (.fixed, _) where !cursor.trailStates: return .solid(cursor.trailColor)
        case (_, .paused): return .hollow
        case (.ink, _): return .solid(k.acting)
        case (.session, .acting), (.session, .observing): return .solid(Self.sessionColor(session) ?? k.acting)
        case (_, .acting): return .solid(k.acting)
        case (_, .observing): return .solid(k.observing)
        case (_, .waiting): return .solid(k.waiting)
        case (_, .error): return .solid(k.error)
        }
    }
}

/// The overlay's agent state for other UIs (the menu-bar glyph). Published by `AgentOverlay` on every change,
/// including the timed ones (error and acting holds running out).
@MainActor public final class AgentStateFeed {
    public static let shared = AgentStateFeed()
    public private(set) var state = AgentState.observing
    private var observers: [(AgentState) -> Void] = []
    public func observe(_ f: @escaping (AgentState) -> Void) { observers.append(f) }
    func publish(_ s: AgentState) {
        guard s != state else { return }
        state = s
        for f in observers { f(s) }
    }
}

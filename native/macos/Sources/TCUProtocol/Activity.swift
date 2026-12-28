import Foundation

/// Process-local event bus from actions/perception/policy to overlay and viewer.
/// It never crosses the socket; it keeps those targets independent of each other.
public struct AppRef: Sendable, Equatable, Hashable {
    public var pid: Int32
    public var bundleIdentifier: String
    public var windowID: UInt32?
    /// The agent conversation driving this app (the policy session key), when known. The overlay hashes it for
    /// `overlay.cursor.trail: "session"`.
    public var session: String?
    public init(pid: Int32, bundleIdentifier: String, windowID: UInt32? = nil, session: String? = nil) {
        self.pid = pid; self.bundleIdentifier = bundleIdentifier; self.windowID = windowID; self.session = session
    }
}

public enum AgentActivityEvent: Sendable {
    case sessionStarted(AppRef)
    case observed(AppRef)
    /// `screenPoint` is in global screen points (top-left origin) when the action has a location.
    /// `clickCount` is the number of presses of a click (1 for every other kind).
    case willAct(AppRef, kind: String, screenPoint: CGPoint?, clickCount: Int = 1)
    case didAct(AppRef, kind: String, screenPoint: CGPoint?)
    /// An action was refused or failed (after `willAct`, or before it when the gate refused).
    case actionFailed(AppRef, kind: String)
    case sessionEnded(AppRef)
    case stoppedByUser
    case turnEnded(conversationID: String?)
}

public protocol AgentActivityObserver: AnyObject, Sendable {
    func handle(_ event: AgentActivityEvent) async
}

public final class AgentActivityHub: @unchecked Sendable {
    public static let shared = AgentActivityHub()
    private let lock = NSLock()
    private var observers: [AgentActivityObserver] = []

    private static let trace = ProcessInfo.processInfo.environment["TCU_DEBUG_ACTIVITY"] == "1"
    public init() {}
    public func add(_ observer: AgentActivityObserver) { lock.withLock { observers.append(observer) } }
    public func post(_ event: AgentActivityEvent) async {
        // Opt-in trace for overlay/viewer debugging; `TCU_DEBUG_ACTIVITY=1` in the service env.
        if Self.trace { FileHandle.standardError.write(Data("[activity] \(event) → \(lock.withLock { observers.count }) observers\n".utf8)) }
        for observer in lock.withLock { observers } { await observer.handle(event) }
    }
}


/// Activations Other Mouse causes on purpose, so the focus guard (TCUPolicy `FocusGuard`) does not undo them.
/// Process-local; lives here because the actions and policy targets both mark them.
/// `.intended`: the app is meant to come to the front (setup flows, `AppModify`, the activation fallback); the guard
/// takes it as the user's choice. `.action`: an action is in flight on the app; its FocusSession re-fronts the user's
/// app itself when it finishes, so the guard stays out. A scope matches by pid or bundle id; with neither, any app.
public final class ExpectedActivations: @unchecked Sendable {
    public enum Kind: Sendable { case intended, action }
    public struct Token: Sendable, Hashable { fileprivate let id: Int }

    public static let shared = ExpectedActivations()

    private struct Entry { var pid: Int32?; var bundleID: String?; var kind: Kind; var handedOff = false; var until = Date.distantFuture }
    private let lock = NSLock()
    private var entries: [Int: Entry] = [:]
    private var next = 0

    public init() {}

    public func begin(pid: Int32? = nil, bundleID: String? = nil, _ kind: Kind) -> Token {
        lock.withLock {
            next += 1
            entries[next] = Entry(pid: pid, bundleID: bundleID, kind: kind)
            return Token(id: next)
        }
    }

    /// A real switch or Bring Here supersedes any temporary focus acquired *before* it.
    /// Only mark open scopes for this process, so the next background action still cleans up.
    public func userSelected(pid: Int32) {
        lock.withLock {
            for id in entries.keys where entries[id]?.pid == pid { entries[id]?.handedOff = true }
        }
    }

    public func handedOff(_ token: Token) -> Bool { lock.withLock { entries[token.id]?.handedOff == true } }

    /// An `.intended` scope still matches for `grace` seconds: the activation notification trails the call.
    public func end(_ token: Token, grace: TimeInterval = 1, now: Date = Date()) {
        lock.withLock {
            if entries[token.id]?.kind == .intended { entries[token.id]?.until = now + grace } else { entries[token.id] = nil }
        }
    }

    /// Fire-and-forget: the product just asked for an activation that may take `seconds` (a cold launch) to land.
    public func expect(pid: Int32? = nil, bundleID: String? = nil, for seconds: TimeInterval, now: Date = Date()) {
        end(begin(pid: pid, bundleID: bundleID, .intended), grace: seconds, now: now)
    }

    /// The scope covering an activation of `pid` (`bundleID`), `.intended` before `.action`.
    public func kind(pid: Int32, bundleID: String?, now: Date = Date()) -> Kind? {
        lock.withLock {
            entries = entries.filter { $0.value.until > now }
            let hits = entries.values.filter { e in
                (e.pid == nil && e.bundleID == nil) || e.pid == pid || (e.bundleID != nil && e.bundleID == bundleID)
            }
            return hits.contains { $0.kind == .intended } ? .intended : hits.first?.kind
        }
    }
}

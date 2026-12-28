import AppKit
import TCUProtocol
import TCUDesk

/// Session-wide focus guard. FocusSession only repairs focus during one action; an agent's app that activates itself
/// between actions (Chromium, seconds after a background launch) would otherwise keep the user's keyboard. While an
/// agent session is open (or an app is launching for one), an agent's app that comes to the front without the user
/// causing it is sent back behind the user's app at once. Apps hold the front by fronting themselves again (the
/// Carbon-era front call, ~1.5 s after a background launch, and repeatedly): the guard keeps bouncing, at most once
/// per 50 ms per app, until the user switches to it. A deliberate switch to a desk app brings its windows here.
/// `TCU_FOCUS_GUARD=0` turns it off.
@MainActor
final class FocusGuard {
    static let shared = FocusGuard()
    static let enabled = ProcessInfo.processInfo.environment["TCU_FOCUS_GUARD"] != "0"
    /// A physical click or switching key at most this long before the activation means the user caused it.
    nonisolated static let userWindow: TimeInterval = 0.35

    /// Re-fronts a pid (TCUActions' SkyLight `setFront`, given by the service); nil keeps the guard off.
    var setFront: (@Sendable (Int32) -> Bool)?
    private var state = FocusGuardState()
    private var observer: NSObjectProtocol?

    /// The pids and bundle ids of the open sessions (PolicyEngine via `onSessionsChanged`).
    func setSessionApps(_ pids: Set<Int32>, bundleIDs: Set<String>) {
        state.agentPIDs = pids
        state.agentBundleIDs = bundleIDs
        update()
    }

    /// Apps whose windows are on a desk (DeskManager via `onChange`).
    func setDeskApps(_ pids: Set<Int32>) {
        state.deskPIDs = pids
        update()
    }

    /// Around `PolicyEngine.launchHidden`: the app is the agent's before its pid is known, and for a few seconds after,
    /// until the new session reports it.
    func beginLaunch(_ bundleID: String) {
        state.launching[bundleID] = .distantFuture
        update()
    }

    func endLaunch(_ bundleID: String, launched: Bool) {
        state.launching[bundleID] = launched ? Date() + 5 : nil
        update()
    }

    private func update(now: Date = Date()) {
        let active = Self.enabled && setFront != nil && state.isActive(now: now)
        if active != (observer != nil) { InputMonitor.setActive(active) }
        if active, observer == nil {
            state.userApp = NSWorkspace.shared.frontmostApplication?.processIdentifier  // in front before the agent came
            observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                MainActor.assumeIsolated { FocusGuard.shared.activated(app) }
            }
        } else if !active, let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            self.observer = nil
            state.forgetUser()
        }
    }

    /// `cause` is read once, when the notification arrives: a wait for `frontmostApplication` must not age the user's
    /// click out of `userWindow`.
    private func activated(_ app: NSRunningApplication?, attempts: Int = 4, cause known: FocusGuardState.Cause? = nil) {
        guard let app else { return }
        let pid = app.processIdentifier, bundleID = app.bundleIdentifier
        let cause = known ?? Self.activationCause(pid: pid, bundleID: bundleID)
        // The workspace front pid can lag the notification. Mark the switch before
        // waiting, or an in-flight action can finish and undo it during that gap.
        if known == nil, cause == .switchApp || (cause == .user && !state.deskPIDs.contains(pid)) {
            ExpectedActivations.shared.userSelected(pid: pid)
        }
        // Only act on what is in front now (a FocusSession may have re-fronted). `frontmostApplication` can also lag
        // the notification (seen with a SkyLight front call from this process): look again a few times.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            if attempts > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    MainActor.assumeIsolated { self?.activated(app, attempts: attempts - 1, cause: cause) }
                }
            }
            return
        }
        let verdict = state.activated(pid: pid, bundleID: bundleID, cause: cause) { p in
            NSRunningApplication(processIdentifier: p).map { !$0.isTerminated } ?? false
        }
        switch verdict {
        case .leave: break
        case .bringHere:
            Task { @MainActor in
                guard self.state.deskPIDs.contains(pid), NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                if await DeskManager.shared.bringHere(pid: pid) {
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { self.state.userApp = pid }
                } else {
                    DeskManager.shared.reportMoveFailure(pid: pid)
                }
            }
        case .bounce(let back):
            // nil: a desk app with no user app on record; the app on top of the user's display instead.
            if let back = back ?? LiveDeskDriver.topApp(excluding: state.deskPIDs.union([pid])) { _ = setFront?(back) }
        case .retry(let after):
            // Rate-limited: look again once the interval is over, if it is still in front.
            DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak self] in
                MainActor.assumeIsolated { self?.activated(NSRunningApplication(processIdentifier: pid), attempts: 0) }
            }
        }
        update()
    }

    /// The user switched to `pid` themselves. Clicks: `.hidSystemState` counts hardware events only (the driver's
    /// clicks and keys go out with `CGEventPostToPid` straight to the target and never pass the HID system), and the
    /// pointer, which synthetic input never moves, must be over one of the app's windows or the Dock's (icons, App
    /// Exposé, Mission Control). Keys: the last app-switching key InputMonitor saw (⌘Tab, launcher hotkeys, Return);
    /// plain typing is left out, so an app that activates itself while the user types is still sent back.
    static func activationCause(pid: Int32, bundleID: String?) -> FocusGuardState.Cause {
        let click = [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown]
            .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? .infinity
        let over = click < userWindow ? windowOwner(at: CGEvent(source: nil)?.location) : nil
        let dock = over.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier } == "com.apple.dock"
        // A shortcut such as ⌘C or Return alone must never pull a hidden app onto the user's display.
        return FocusGuardState.classify(sinceClick: click, clickOnApp: over == pid || dock,
                                        sinceAppSwitch: InputMonitor.takeAppSwitch(),
                                        sinceSwitchKey: InputMonitor.secondsSinceSwitchKey,
                                        expected: ExpectedActivations.shared.kind(pid: pid, bundleID: bundleID))
    }

    /// Owner of the topmost on-screen window under `point` (global, top-left origin), skipping our own overlays.
    private static func windowOwner(at point: CGPoint?) -> Int32? {
        guard let point else { return nil }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard let owner = w[kCGWindowOwnerPID as String] as? Int32, owner != getpid(),
                  (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b), r.contains(point) else { continue }
            return owner
        }
        return nil
    }
}

/// The guard's decisions, without AppKit (unit-tested).
struct FocusGuardState {
    /// What brought an app to the front, as far as the guard can tell.
    enum Cause { case switchApp, user, intended, action, unknown }
    /// `bounce(to: nil)`: a desk app must leave the front but there is no user app on record (the caller picks the
    /// app on top of the user's display). `retry`: bounced too recently; check again after the interval.
    enum Verdict: Equatable { case leave, bringHere, bounce(to: Int32?), retry(after: TimeInterval) }

    /// Apps agents are driving (session pids).
    var agentPIDs: Set<Int32> = []
    /// Their bundle ids: another process of the same app (a helper, a relaunched instance) is the agent's too.
    var agentBundleIDs: Set<String> = []
    /// Only an explicit switch or Bring Here can pull a desk app onto the physical display.
    var deskPIDs: Set<Int32> = []
    /// Bundle ids launching for an agent → until when they count as the agent's.
    var launching: [String: Date] = [:]
    /// The app the user has (or last had) in front: any other app, and an agent's app only once the user switched to
    /// it (or it was in front when the guard started), until something else comes to the front.
    var userApp: Int32?
    private var lastBounce: [Int32: Date] = [:]
    /// Bouncing takes 6-23 ms; an app that fronts itself in a loop gets at most one bounce per interval.
    static let bounceInterval: TimeInterval = 0.05

    init(agentPIDs: Set<Int32> = [], agentBundleIDs: Set<String> = [], deskPIDs: Set<Int32> = [],
         launching: [String: Date] = [:], userApp: Int32? = nil) {
        self.agentPIDs = agentPIDs; self.agentBundleIDs = agentBundleIDs; self.deskPIDs = deskPIDs
        self.launching = launching; self.userApp = userApp
    }

    /// The guard went idle: who the user had in front, and the bounce times, start over next time.
    mutating func forgetUser() { userApp = nil; lastBounce = [:] }

    func isActive(now: Date) -> Bool { !agentPIDs.isEmpty || !deskPIDs.isEmpty || launching.values.contains { $0 > now } }

    func isAgent(_ pid: Int32, bundleID: String?, now: Date) -> Bool {
        agentPIDs.contains(pid) || bundleID.map(agentBundleIDs.contains) == true
            || bundleID.flatMap { launching[$0] }.map { $0 > now } == true
    }

    /// `pid` came to the front: leave it, put the user's app back, or look again shortly.
    mutating func activated(pid: Int32, bundleID: String?, cause: Cause, now: Date = Date(),
                            isAlive: (Int32) -> Bool) -> Verdict {
        let onDesk = deskPIDs.contains(pid)
        guard onDesk || isAgent(pid, bundleID: bundleID, now: now) else {
            userApp = pid
            return .leave
        }
        switch cause {
        case .switchApp:
            if onDesk { return .bringHere }
            userApp = pid
            return .leave
        case .user where !onDesk, .intended where !onDesk: userApp = pid; return .leave
        case .intended: return .leave  // the product fronted it for a moment (activation fallback) and re-fronts after
        case .action: return .leave    // its FocusSession puts the user's app back when the action ends
        case .user, .unknown: break
        }
        var back = userApp == pid ? nil : userApp
        if let b = back, !isAlive(b) { userApp = nil; back = nil }
        guard back != nil || onDesk else { return .leave }  // nothing to go back to
        if let last = lastBounce[pid], now.timeIntervalSince(last) < Self.bounceInterval - 0.001 {  // 1 ms: timer slop
            return .retry(after: Self.bounceInterval - now.timeIntervalSince(last))
        }
        lastBounce[pid] = now
        return .bounce(to: back)
    }

    static func classify(sinceClick: TimeInterval, clickOnApp: Bool, sinceAppSwitch: TimeInterval,
                         sinceSwitchKey: TimeInterval, expected: ExpectedActivations.Kind?) -> Cause {
        if sinceAppSwitch < 0.65 || (sinceClick < FocusGuard.userWindow && clickOnApp) { return .switchApp }
        return cause(userCaused: sinceSwitchKey < FocusGuard.userWindow, expected: expected)
    }

    /// The user's own switch wins over the product's scopes (a click during an action is still the user's).
    static func cause(userCaused: Bool, expected: ExpectedActivations.Kind?) -> Cause {
        if userCaused { return .user }
        switch expected {
        case .intended: return .intended
        case .action: return .action
        case nil: return .unknown
        }
    }
}

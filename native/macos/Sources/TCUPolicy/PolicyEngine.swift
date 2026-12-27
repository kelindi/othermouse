import AppKit
import IOKit.pwr_mgt
import TCUProtocol
import TCUDesk

/// Sessions, turn/stop state and the request gate.
public final class PolicyEngine: @unchecked Sendable {
    public static let shared = PolicyEngine(environment: .live)

    /// Side effects the gate needs, injectable so tests never touch real apps or TCC.
    public struct Environment: Sendable {
        public var permissions: @Sendable () -> TCUPermissionsStatus
        public var screenLocked: @Sendable () -> Bool
        public var resolve: @Sendable (String) throws -> AppTarget
        public var runningPID: @Sendable (AppTarget) -> Int32?
        /// Launches a target that is not running (hidden, not activated) for a conversation, waits for a window,
        /// returns its pid.
        public var launch: @Sendable (AppTarget, _ conversation: String) async throws -> Int32
        public var permissionsWindowOpen: @Sendable () async -> Bool
        public var showPermissionsWindow: @Sendable () async -> Void
        /// The apps hosting the sending process (its terminal, editor or agent app): forbidden for it.
        public var agentHosts: @Sendable (Int32) -> [HostApp]
        /// Process-level foreground signal: conservative when window identity is unavailable.
        public var frontmostPID: @Sendable () -> Int32?

        public init(permissions: @escaping @Sendable () -> TCUPermissionsStatus,
                    screenLocked: @escaping @Sendable () -> Bool,
                    resolve: @escaping @Sendable (String) throws -> AppTarget,
                    runningPID: @escaping @Sendable (AppTarget) -> Int32?,
                    launch: @escaping @Sendable (AppTarget, _ conversation: String) async throws -> Int32,
                    permissionsWindowOpen: @escaping @Sendable () async -> Bool,
                    showPermissionsWindow: @escaping @Sendable () async -> Void,
                    agentHosts: @escaping @Sendable (Int32) -> [HostApp] = { _ in [] },
                    frontmostPID: @escaping @Sendable () -> Int32? = { nil }) {
            self.permissions = permissions; self.screenLocked = screenLocked; self.resolve = resolve
            self.runningPID = runningPID; self.launch = launch
            self.permissionsWindowOpen = permissionsWindowOpen; self.showPermissionsWindow = showPermissionsWindow
            self.agentHosts = agentHosts; self.frontmostPID = frontmostPID
        }
    }

    public struct Session: Sendable {
        public var conversation: String
        public var senderPID: Int32
        public var model: String?
        public var app: ResolvedApp
        public var turn: String
        public var startedAt: Date
        public var lastActivity: Date
    }

    struct Conversation {
        var currentTurn: String
        var endedTurns: [String] = []
        /// Pause: the conversation's next request is refused once, so the agent hears about the stop; then it works again.
        var stopped = false
        /// "Stop Using <App>" from the status menu: refused until a real turn end or the menu's Resume.
        var stoppedApps: Set<String> = []
        var permissionsPromptTurn: String?
    }

    static let gatedTypes: Set<String> = [
        ComputerUseIPCAppGetSnapshotRequest.typeName, ComputerUseIPCAppStartRequest.typeName,
        ComputerUseIPCAppStopRequest.typeName, ComputerUseIPCAppModifyRequest.typeName,
        ComputerUseIPCAppPerformActionRequest.typeName, TCULiveRequest.typeName, TCUAnnotationRequest.typeName,
    ]
    /// Requests that change an app (wait while the user controls it in the viewer); reads go ahead.
    static let actingTypes: Set<String> = [
        ComputerUseIPCAppPerformActionRequest.typeName, ComputerUseIPCAppModifyRequest.typeName,
    ]
    static let sessionCreatingTypes: Set<String> = [
        ComputerUseIPCAppGetSnapshotRequest.typeName, ComputerUseIPCAppStartRequest.typeName,
    ]
    static let idleSessionTimeout: TimeInterval = 600

    let env: Environment
    let hub: AgentActivityHub
    private let lock = NSLock()
    private var sessions: [String: Session] = [:]   // key: conversation + "\n" + bundleId
    private var conversations: [String: Conversation] = [:]
    private var displayAssertion: IOPMAssertionID?
    private let holdDisplayAwake: Bool

    /// The desk viewer's "click to control" (TCUViewer); a fresh one in tests.
    public var userControl = UserControl.shared
    /// How long an action waits for the user to let go of the app before it fails (capped by the request deadline).
    public var userControlWait: TimeInterval = 30
    /// Opt-in; does not replace existing pause, viewer ownership or app-policy checks.
    /// Foreground process is deliberately conservative, even when two windows share it.
    public var yieldToForegroundUser = ProcessInfo.processInfo.environment["TCU_SPATIAL_YIELD"] == "1"
    /// Optional additional per-action native review; never substitutes for existing host policies.
    public var reviewSpatialIntent = ProcessInfo.processInfo.environment["TCU_SPATIAL_REVIEW"] == "1"
    public var reviewSpatialAction: (@Sendable (String, String, Date) async -> Bool)? = { app, action, deadline in
        await ConsentPanel.confirm(title: "Review next action", question: "Other Mouse wants to use \(app).",
            detail: action, allow: "Allow this action", deadline: deadline)
    }
    static func spatialActionLabel(_ typeName: String, request: Data) -> String? {
        if typeName == ComputerUseIPCAppModifyRequest.typeName,
           let r = try? JSONDecoder().decode(ComputerUseIPCAppModifyRequest.self, from: request) {
            return r.modification == .activate ? "Bring this app to the foreground" : "Deactivate this app"
        }
        guard typeName == ComputerUseIPCAppPerformActionRequest.typeName,
              let r = try? JSONDecoder().decode(ComputerUseIPCAppPerformActionRequest.self, from: request) else { return nil }
        // Action type only. Do not put pasted or typed private content in a transient system panel.
        switch r.action {
        case .click: return "Click a control or coordinate"
        case .performSecondaryAction: return "Invoke a secondary UI action"
        case .setValue: return "Change the value of a control"
        case .selectText: return "Select text"
        case .scroll: return "Scroll the target UI"
        case .drag: return "Drag within the app"
        case .pressKey: return "Send a keyboard shortcut or key"
        case .type: return "Type text into the app"
        case .paste: return "Paste text into the app"
        @unknown default: return nil
        }
    }

    func userOwnsForeground(_ app: ResolvedApp) -> Bool {
        // No foreground signal is not evidence that the user has handed control back.
        guard yieldToForegroundUser else { return false }
        guard let foreground = env.frontmostPID() else { return true }
        return foreground == app.pid
    }
    /// Set by the lock-screen feature: try an auto-unlock for this conversation; true when unlocked.
    public var screenUnlocker: (@Sendable (_ conversationID: String) async -> Bool)?
    /// Called (on any thread) with the new session count whenever sessions start or end.
    public var onSessionsChanged: (@Sendable (Int) -> Void)?
    /// The user stopped what was running (Pause) / resumed from the menu (hosts are told, open cards answer "Don't allow").
    public var onUserStopped: (@Sendable () -> Void)?
    public var onUserResumed: (@Sendable () -> Void)?

    public init(environment: Environment, hub: AgentActivityHub = .shared, holdDisplayAwake: Bool = true) {
        self.env = environment; self.hub = hub; self.holdDisplayAwake = holdDisplayAwake
    }

    public var activeSessions: [Session] { lock.withLock { Array(sessions.values) } }

    private static func key(_ conversation: String, _ bundleID: String) -> String { conversation + "\n" + bundleID }

    // MARK: Gate

    public func gate(typeName: String, request: Data, context: RequestContext) async throws -> RequestContext {
        guard Self.gatedTypes.contains(typeName) else { return context }
        if PauseState.isPaused { throw ServiceError(.userStoppedSession, PauseState.message) }  // status menu → Pause
        let observationOnly = context.isPostActionObservation
        if observationOnly && typeName != ComputerUseIPCAppPerformActionRequest.typeName {
            throw ServiceError(.invalidRequest, "Observation-only context cannot dispatch input.")
        }
        let acting = Self.actingTypes.contains(typeName) && !observationOnly
        let conversation = context.turn?.conversationID ?? "default"
        let turn = context.turn?.turnID ?? "default"

        var timing = LiveTiming()
        let live = typeName == TCULiveRequest.typeName || typeName == TCUAnnotationRequest.typeName
        // 1. Permissions.
        let perms = env.permissions()
        if !(perms.accessibility && perms.screenRecording) {
            if await env.permissionsWindowOpen() { throw Self.permissionsPending }
            let firstThisTurn = lock.withLock { () -> Bool in
                var c = conversations[conversation] ?? Conversation(currentTurn: turn)
                defer { conversations[conversation] = c }
                if c.permissionsPromptTurn == turn { return false }
                c.permissionsPromptTurn = turn
                return true
            }
            if firstThisTurn {
                await env.showPermissionsWindow()
                throw Self.permissionsPending
            }
            throw ServiceError(.permissionsNotGranted, "Other Mouse needs Accessibility and Screen Recording permission. "
                + "Grant them in System Settings > Privacy & Security, then try again.")
        }

        // 2. Lock screen.
        if env.screenLocked() {
            if live { throw ServiceError(.screenLocked, "Live session stopped because the screen locked.") }
            let unlocked = await screenUnlocker?(conversation) ?? false
            if !unlocked {
                throw ServiceError(.screenLocked,
                    "The screen is locked. Computer Use cannot see or control apps until the user unlocks it.")
            }
        }

        // 3. Resolve and forbid.
        struct AppField: Decodable { var app: String }
        let input: String
        do { input = try JSONDecoder().decode(AppField.self, from: request).app } catch {
            throw ServiceError(.invalidRequest, "Invalid \(typeName): \(error)")
        }
        let target = try env.resolve(input)
        if AppPolicy.isForbidden(target.bundleIdentifier) {
            throw ServiceError(.appNotAllowed, "Computer Use is not allowed to use the app '\(target.bundleIdentifier)'.")
        }
        let hosts = env.agentHosts(context.senderPID)
        if let host = hosts.first(where: { $0.bundleID == target.bundleIdentifier }) {
            throw ServiceError(.appNotAllowed, AppPolicy.hostRefusal(host))
        }

        if reviewSpatialIntent && typeName == TCULiveRequest.typeName {
            throw ServiceError(.userStoppedSession, "Live requests are disabled while per-action review is enabled. Use individual native actions.")
        }
        if live {
            let policy = AppPolicy.evaluate(target, hosts: hosts)
            guard policy.decision == .allowed, AppPolicy.supportsLive(target.bundleIdentifier) else {
                throw ServiceError(.appNotAllowed, "This app cannot be used in live mode.")
            }
        }
        // 4. Turn end / Esc.
        try lock.withLock { try observeTurn(conversation, turn, bundleID: target.bundleIdentifier) }

        // 5. Session.
        let key = Self.key(conversation, target.bundleIdentifier)
        let creating = Self.sessionCreatingTypes.contains(typeName)
        let app: ResolvedApp
        if creating {
            let pid: Int32
            if let running = env.runningPID(target) { pid = running } else { pid = try await env.launch(target, conversation) }
            app = ResolvedApp(pid: pid, bundleIdentifier: target.bundleIdentifier, appPath: target.appPath,
                              displayName: target.displayName, session: conversation)
            let (started, count) = lock.withLock { () -> (Bool, Int) in
                let now = Date()
                let isNew = sessions[key] == nil
                var s = sessions[key] ?? Session(conversation: conversation, senderPID: context.senderPID, model: context.turn?.model, app: app, turn: turn, startedAt: now, lastActivity: now)
                s.app = app; s.turn = turn; s.senderPID = context.senderPID; s.model = context.turn?.model; s.lastActivity = now
                sessions[key] = s
                if isNew { updateDisplayAssertion() }
                return (isNew, sessions.count)
            }
            if started {
                onSessionsChanged?(count)
                await hub.post(.sessionStarted(app.ref))
            }
        } else {
            guard let session = lock.withLock({ sessions[key] }), session.turn == turn else {
                throw ServiceError(.noActiveSession,
                    "You first must call `get_app_state` for '\(target.displayName)' in this turn.")
            }
            guard let pid = env.runningPID(target) else {
                await endSessions { $0.conversation == conversation && $0.app.bundleIdentifier == target.bundleIdentifier }
                throw ServiceError(.runningApplicationNotFound,
                    "Could not find a running application for '\(target.bundleIdentifier)'.")
            }
            app = ResolvedApp(pid: pid, bundleIdentifier: target.bundleIdentifier, appPath: target.appPath,
                              displayName: target.displayName, session: conversation)
        }

        // Post-action observations revalidate the exact app and session, but never
        // request consent again for a mutation that has already completed.
        if observationOnly && context.app != app {
            throw ServiceError(.invalidApp, "Target changed before observation.")
        }
        // Refuse before dispatch, rather than silently replaying an action later.
        if (acting || live) && userOwnsForeground(app) {
            throw ServiceError(.userStoppedSession, "The target app is in the foreground. Wait for the user to leave it and re-observe before any action.")
        }
        if live && (userControl.isControlling(app.pid) || !canContinueLive(app: app, turn: turn)) {
            throw ServiceError(.userStoppedSession, "Live session interrupted. Wait for handback and observe again.")
        }
        // 6. The user stepped in through the desk viewer: actions on that app wait until they let go (bounded by
        // the request's deadline), so the agent never fights the user's own clicks and keys.
        if acting, userControl.isControlling(app.pid) {
            let limit = min(Date().addingTimeInterval(userControlWait), (context.deadline ?? .distantFuture) - 1)
            guard await userControl.waitUntilReleased(app.pid, deadline: limit) else {
                throw ServiceError(.unknownError, DeskText.userIsControlling(app.displayName))
            }
        }

        // 7. The viewer wait and consent prompt both suspend this request. Revalidate
        // the exact session, target PID and current ownership before and after review.
        // Approval is not permission to act on a replacement process or stale turn.
        let spatialAction = (yieldToForegroundUser || reviewSpatialIntent) && acting
        if spatialAction && !canDispatchSpatialAction(app: app, target: target, turn: turn, deadline: context.deadline) {
            throw ServiceError(.userStoppedSession, "Target or ownership changed. Observe again before retrying.")
        }
        if reviewSpatialIntent && acting {
            let deadline = min(context.deadline ?? .distantFuture, Date().addingTimeInterval(30))
            guard let description = Self.spatialActionLabel(typeName, request: request),
                  let review = reviewSpatialAction, await review(app.displayName, description, deadline),
                  canDispatchSpatialAction(app: app, target: target, turn: turn, deadline: deadline) else {
                throw ServiceError(.userStoppedSession, "Action not approved or session changed. Observe again before retrying.")
            }
        }
        lock.withLock { sessions[key]?.lastActivity = Date() }
        var gated = context
        gated.app = app
        if live { timing.record("gate") }
        return gated
    }

    private func canDispatchSpatialAction(app: ResolvedApp, target: AppTarget, turn: String, deadline: Date?) -> Bool {
        (deadline.map { Date() < $0 } ?? true) && env.runningPID(target) == app.pid
            && canContinueLive(app: app, turn: turn)
    }

    /// Synchronous last check at the native input boundary, after any outstanding AX calls.
    public func canContinueLive(app: ResolvedApp, turn: String) -> Bool {
        let perms = env.permissions()
        guard perms.accessibility, perms.screenRecording, let conversation = app.session, !PauseState.isPaused, !env.screenLocked(),
              !userControl.isControlling(app.pid), !userOwnsForeground(app) else { return false }
        return lock.withLock {
            guard let s = sessions[Self.key(conversation, app.bundleIdentifier)],
                  s.app == app, s.turn == turn, let c = conversations[conversation] else { return false }
            return c.currentTurn == turn && !c.stopped && !c.stoppedApps.contains(app.bundleIdentifier)
                && !c.endedTurns.contains(turn)
        }
    }

    static let permissionsPending = ServiceError(.permissionsPending,
        "Waiting for the user to grant Other Mouse permissions; call this tool again.")

    /// Must hold `lock`. Ended turns stay ended. A stop is one refusal: the first request after it fails with the stop
    /// message and clears it, so the agent is told once and nothing stays blocked.
    private func observeTurn(_ conversation: String, _ turn: String, bundleID: String) throws {
        var c = conversations[conversation] ?? Conversation(currentTurn: turn)
        if c.currentTurn != turn { c.currentTurn = turn }
        let stopped = c.stopped
        c.stopped = false
        conversations[conversation] = c
        if c.endedTurns.contains(turn) {
            throw ServiceError(.turnEnded, "Computer Use is unavailable because the current turn ended. "
                + "It will work again after the next user message.")
        }
        if stopped { throw Self.userStopped }
        if c.stoppedApps.contains(bundleID) {
            throw ServiceError(.userStoppedSession, "The user stopped Computer Use for this app. "
                + "It will work again after the next user message.")
        }
    }

    /// Model-visible. A stop aborts what the agent was doing; it does not keep Computer Use off by itself.
    static let userStopped = ServiceError(.userStoppedSession,
        "The user stopped what you were doing. Stop, and ask the user how they want to continue.")

    /// True while "Stop Using <App>" holds for some conversation (the menu then offers Resume).
    public var hasStoppedConversations: Bool {
        lock.withLock { conversations.values.contains { !$0.stoppedApps.isEmpty } }
    }

    /// The menu's Resume: every stop is lifted (the user said so; no turn end needed).
    public func resume() {
        lock.withLock {
            for name in conversations.keys { conversations[name]?.stopped = false; conversations[name]?.stoppedApps = [] }
        }
        onUserResumed?()
    }

    // MARK: Session lifecycle

    @discardableResult
    public func endSessions(where predicate: (Session) -> Bool) async -> [Session] {
        let (ended, count) = lock.withLock { () -> ([Session], Int) in
            let ended = sessions.values.filter(predicate)
            for s in ended {
                sessions[Self.key(s.conversation, s.app.bundleIdentifier)] = nil
            }
            if !ended.isEmpty { updateDisplayAssertion() }
            return (ended, sessions.count)
        }
        if !ended.isEmpty { onSessionsChanged?(count) }
        for s in ended { await hub.post(.sessionEnded(s.app.ref)) }
        return ended
    }

    public func stopSession(conversation: String, bundleID: String) async {
        await endSessions { $0.conversation == conversation && $0.app.bundleIdentifier == bundleID }
    }

    public func appTerminated(pid: Int32) async {
        await endSessions { $0.app.pid == pid }
    }

    public func expireIdleSessions(now: Date = Date()) async {
        await endSessions { now.timeIntervalSince($0.lastActivity) > Self.idleSessionTimeout }
    }

    /// Must hold `lock`. While ≥ 1 session exists, keep the display awake.
    private func updateDisplayAssertion() {
        guard holdDisplayAwake else { return }
        if !sessions.isEmpty && displayAssertion == nil {
            var id: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "Other Mouse display sleep prevention" as CFString, &id) == kIOReturnSuccess {
                displayAssertion = id
            }
        } else if sessions.isEmpty, let id = displayAssertion {
            IOPMAssertionRelease(id)
            displayAssertion = nil
        }
    }

    // MARK: Turn end and stop

    /// `idle`: the host's idle fallback, not a harness: it ends the turn but never lifts a stop. A real end lifts
    /// the stops of that one conversation; `"*"` (every conversation) never lifts stops.
    public func turnEnded(threadID: String, turnID: String?, idle: Bool = false) async {
        let all = threadID == "*"
        let affected = lock.withLock { () -> Set<String> in
            var names = all ? Set(conversations.keys).union(sessions.values.map(\.conversation)) : [threadID]
            if names.isEmpty && !all { names = [threadID] }
            for name in names {
                var c = conversations[name] ?? Conversation(currentTurn: turnID ?? "default")
                if !idle && !all {
                    c.stopped = false
                    c.stoppedApps = []
                }
                c.endedTurns.append(turnID ?? c.currentTurn)
                if c.endedTurns.count > 32 { c.endedTurns.removeFirst(c.endedTurns.count - 32) }
                conversations[name] = c
            }
            return names
        }
        await endSessions { affected.contains($0.conversation) }
        await hub.post(.turnEnded(conversationID: all ? nil : threadID))
    }

    /// `bundleID` nil (status menu Pause) aborts what is running: all sessions end, hosts abort their running js (`onUserStopped`),
    /// and the next request of every conversation the driver knows is refused once with the stop message. Nothing stays
    /// blocked after that. Status menu "Stop Using <App>": only that app, for the conversations using it, until their
    /// next real turn end or the menu's Resume.
    public func stopAgents(bundleID: String? = nil) async {
        let any = lock.withLock { () -> Bool in
            let hit = sessions.values.filter { bundleID == nil || $0.app.bundleIdentifier == bundleID }
            if let bundleID {
                for name in Set(hit.map(\.conversation)) { conversations[name]?.stoppedApps.insert(bundleID) }
                return !hit.isEmpty
            }
            // Only agents that are using an app right now are stopped: an agent that was doing nothing is not told.
            for s in hit {
                var c = conversations[s.conversation] ?? Conversation(currentTurn: s.turn)
                c.stopped = true
                conversations[s.conversation] = c
            }
            return !hit.isEmpty
        }
        guard any else { return }
        if bundleID == nil {
            await hub.post(.stoppedByUser)
            onUserStopped?()
        }
        await endSessions { bundleID == nil || $0.app.bundleIdentifier == bundleID }
    }

}

// MARK: - Live environment

extension PolicyEngine.Environment {
    public static let live = PolicyEngine.Environment(
        permissions: { PermissionsWindowController.status() },
        screenLocked: {
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
        },
        resolve: { try AppResolver.resolve($0) },
        runningPID: { target in
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleIdentifier)
                .filter { !$0.isTerminated }
            let match = running.first { $0.bundleURL?.standardizedFileURL.path == target.appPath } ?? running.first
            return match?.processIdentifier
        },
        launch: { target, conversation in try await launchHidden(target, conversation: conversation) },
        permissionsWindowOpen: { await MainActor.run { PermissionsWindowController.shared.isOpen || OnboardingWindowController.shared.isOpen } },
        showPermissionsWindow: { await PermissionsWindowController.shared.show() },
        agentHosts: { AgentHosts.apps(of: $0) },
        frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    )

    /// Opens the app hidden and inactive, waits up to 10 s for a window, then unhides it without activating.
    /// Hidden first: a visible-but-inactive launch makes TextEdit defer its first window until activation.
    /// Unhidden after: a hidden app's windows aren't drawn, so the agent cursor/lens skip them, the PiP viewer
    /// has nothing to stream, and ⌘-chord sheets (⌘W's save prompt) never attach. `unhide()` doesn't activate,
    /// so the window sits behind the user's front app. Apps that activate themselves anyway (Chromium, seconds in)
    /// are sent back by the focus guard, which counts the app as the agent's from before it has a pid.
    /// With desks on, an app this launch starts goes onto the conversation's desk while still hidden: its Space is the
    /// desk's before it has a window (so later windows, panels and sheets open there too) and what opened before that
    /// is moved in; unhiding then shows it only on the desk. An app that was already running is never moved.
    static func launchHidden(_ target: AppTarget, conversation: String = "default") async throws -> Int32 {
        await FocusGuard.shared.beginLaunch(target.bundleIdentifier)
        let alreadyRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleIdentifier)
            .filter { !$0.isTerminated }.isEmpty
        let desk = await DeskManager.shared.prepare(conversation: conversation, alreadyRunning: alreadyRunning)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        config.addsToRecentItems = false
        let launched: NSRunningApplication
        do {
            launched = try await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: target.appPath), configuration: config)
        } catch {
            await FocusGuard.shared.endLaunch(target.bundleIdentifier, launched: false)
            throw ServiceError(.runningApplicationNotFound,
                "Could not find a running application for '\(target.bundleIdentifier)'.")
        }
        var app = launched
        if let desk, !(await DeskManager.shared.adopt(pid: app.processIdentifier, slot: desk)) {
            // Handed back an instance that was still quitting: the new one comes up under another pid. Adopt that.
            if let fresh = await freshInstance(of: target.bundleIdentifier, not: app.processIdentifier) {
                app = fresh
                await DeskManager.shared.adopt(pid: fresh.processIdentifier, slot: desk)
            }
        }
        let pid = app.processIdentifier
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline && !hasWindow(pid: pid) {
            try? await Task.sleep(for: .milliseconds(desk == nil ? 100 : 50))
        }
        if desk != nil { await DeskManager.shared.settle(pid: pid) }
        app.unhide()
        await FocusGuard.shared.endLaunch(target.bundleIdentifier, launched: true)
        return pid
    }

    /// A live instance of `bundleID` other than `pid`, waited for up to 3 s.
    static func freshInstance(of bundleID: String, not pid: Int32) async -> NSRunningApplication? {
        for _ in 0..<30 {
            if let a = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first(where: { $0.processIdentifier != pid && !$0.isTerminated }) { return a }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    static func hasWindow(pid: Int32) -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains {
            ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
        }
    }
}

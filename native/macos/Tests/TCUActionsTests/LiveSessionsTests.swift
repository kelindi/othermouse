import Foundation
import TCUPerception
import TCUProtocol
import Testing
@testable import TCUActions

private actor FakeLiveMonitor: LiveObserving {
    var presses: [Int] = []
    var stops = 0
    private var invalidated = false
    func invalidateNext() { invalidated = true }
    private let labels: [String]
    private let changed: Bool
    private let beforePress: @Sendable () -> Void
    init(labels: [String] = ["Open", "Save"], changed: Bool = false,
         beforePress: @escaping @Sendable () -> Void = {}) {
        self.labels = labels; self.changed = changed; self.beforePress = beforePress
    }

    func observe(pid: Int32, includeImage: Bool) async throws -> LiveFrame {
        LiveFrame(windowID: UInt32(pid), revision: "revision", fingerprint: "state", options: labels,
                  image: includeImage ? "picture" : nil)
    }

    private var whileChecking: (@Sendable () async throws -> Void)?
    func whenChecking(_ hook: @escaping @Sendable () async throws -> Void) { whileChecking = hook }
    func changed(revision: String) async throws -> Bool {
        let hook = whileChecking
        whileChecking = nil
        try await hook?()
        return changed
    }

    func press(index: Int, revision: String, allowed: @Sendable () -> Bool) async throws {
        beforePress()
        guard allowed() else { throw ServiceError(.userStoppedSession, "Lost authority before input") }
        if invalidated { invalidated = false; throw LiveInvalidation.changedBeforePress }
        presses.append(index)
    }

    func stop() async { stops += 1 }
}

private struct Run: Sendable {
    let id = UUID()
    let connection = UUID()
    let app: ResolvedApp
    init(_ pid: Int32 = 42, session: String = "primary") {
        app = ResolvedApp(pid: pid, bundleIdentifier: "test.app", appPath: "/Test.app",
                          displayName: "Test", session: session)
    }

    var context: RequestContext {
        var context = RequestContext(senderPID: 17, turn: TurnMetadata(sessionID: app.session, turnID: "turn"), app: app)
        context.connectionID = connection
        return context
    }

    func request(_ operation: TCULiveRequest.Operation, images: Bool? = nil, revision: String = "revision",
                 index: Int = 1, label: String = "Save") -> TCULiveRequest {
        TCULiveRequest(app: app.appPath, session: id, operation: operation, images: images,
                       revision: revision, index: index, label: label)
    }
}

private struct LiveFixture {
    let writers = AppWriters()
    let sessions: LiveSessions
    init(user: UserControl = UserControl(), hub: AgentActivityHub = AgentActivityHub(),
         valid: @escaping LiveSessions.Valid = { _, _ in true },
         make: @escaping @Sendable () -> FakeLiveMonitor = { FakeLiveMonitor() }) {
        sessions = LiveSessions(hub: hub, writers: writers, user: user, valid: valid, makeMonitor: make)
    }

    @discardableResult
    func begin(_ run: Run, images: Bool = false) async throws -> TCULiveResult {
        _ = try await sessions.run(run.request(.begin, images: images), run.context)
        return try await sessions.run(run.request(.observe), run.context)
    }

    func failure(_ request: TCULiveRequest, _ context: RequestContext) async throws -> ServerErrorCode? {
        do { _ = try await sessions.run(request, context); return nil }
        catch let e as ServiceError { return e.code }
    }

    func checkReleased(_ run: Run) throws {
        try writers.acquire(run.app.pid)
        writers.release(run.app.pid)
    }
}

@Suite struct LiveSessionsTests {
    @Test func staleBeforePressAllowsFreshObservation() async throws {
        let monitor = FakeLiveMonitor()
        let f = LiveFixture(make: { monitor })
        let run = Run()
        try await f.begin(run)
        await monitor.invalidateNext()
        let status = try await f.sessions.run(run.request(.press), run.context)
        #expect(status.rejectedBeforePress == true)
        #expect(await monitor.presses.isEmpty)
        _ = try await f.sessions.run(run.request(.observe), run.context)
        _ = try await f.sessions.run(run.request(.press), run.context)
        #expect(await monitor.presses == [1])
        await f.sessions.disconnect(run.connection)
    }

    @Test func requiresBoundContextAndCurrentPolicy() async throws {
        let f = LiveFixture(valid: { _, _ in false })
        let run = Run()
        var ctx = run.context
        ctx.connectionID = nil
        #expect(try await f.failure(run.request(.begin), ctx) == .noActiveSession)
        ctx = run.context
        ctx.turn = nil
        #expect(try await f.failure(run.request(.begin), ctx) == .noActiveSession)
        ctx = run.context
        ctx.app = nil
        #expect(try await f.failure(run.request(.begin), ctx) == .noActiveSession)
        #expect(try await f.failure(run.request(.begin), run.context) == .userStoppedSession)
        try f.checkReleased(run)
    }

    @Test func advanceResolvesByLabelAndRequiresAChangedFrame() async throws {
        let monitor = FakeLiveMonitor()
        let f = LiveFixture(make: { monitor })
        let run = Run()
        try await f.begin(run)
        let ack = try await f.sessions.run(run.request(.advance, index: 0, label: "Save"), run.context)
        #expect(ack.fingerprint == "state" && ack.rejectedBeforePress == nil)
        let again = try await f.sessions.run(run.request(.advance), run.context)
        #expect(again.rejectedBeforePress == true)
        #expect(await monitor.presses == [1])
        await f.sessions.disconnect(run.connection)
        try f.checkReleased(run)
    }

    @Test func advanceRejectsDuplicateButtonsAndRevocation() async throws {
        let monitor = FakeLiveMonitor(labels: ["Open", "Save", "Save"])
        let f = LiveFixture(make: { monitor })
        let run = Run()
        try await f.begin(run)
        let result = try await f.sessions.run(run.request(.advance), run.context)
        #expect(result.rejectedBeforePress == true)
        await f.sessions.disconnect(run.connection)
        #expect(try await f.failure(run.request(.advance), run.context) == .noActiveSession)
        #expect(await monitor.presses.isEmpty)
    }

    @Test func onePressPerObservationAndIdempotentCleanup() async throws {
        let monitor = FakeLiveMonitor()
        let f = LiveFixture(make: { monitor })
        let run = Run()
        let frame = try await f.begin(run, images: true)
        #expect(frame.windowID == 42 && frame.revision == "revision" && frame.fingerprint == "state")
        #expect(frame.options == ["Open", "Save"] && frame.image == "picture")
        #expect(try await f.sessions.run(run.request(.changed), run.context).changed == false)
        _ = try await f.sessions.run(run.request(.press), run.context)
        #expect(try await f.failure(run.request(.press), run.context) == .invalidRequest)
        await f.sessions.close(run.id, connection: run.connection)
        #expect(await monitor.stops == 1)
        #expect(await monitor.presses == [1])
        try f.checkReleased(run)
    }

    @Test func badTargetsAndChangedFramesEndTheLease() async throws {
        let run = Run()
        for request in [run.request(.press, revision: "older"), run.request(.press, index: -1),
                        run.request(.press, index: 3), run.request(.press, label: "Open"),
                        run.request(.press, index: 0, label: "Open")] {
            let monitor = FakeLiveMonitor(labels: ["Open", "Save", "Open"])
            let f = LiveFixture(make: { monitor })
            let frame = try await f.begin(run)
            #expect(frame.image == nil)
            #expect(try await f.failure(request, run.context) == .invalidRequest)
            #expect(await monitor.presses.isEmpty)
            try f.checkReleased(run)
        }
        let f = LiveFixture(make: { FakeLiveMonitor(changed: true) })
        try await f.begin(run)
        #expect(try await f.sessions.run(run.request(.changed), run.context).changed == true)
        #expect(try await f.failure(run.request(.press), run.context) == .invalidRequest)
        try f.checkReleased(run)
    }

    @Test func exclusivePerProcessAndIsolatedByConnectionConversationAndTurn() async throws {
        let f = LiveFixture()
        let a = Run(), b = Run(43, session: "secondary"), samePID = Run(42, session: "secondary")
        try f.writers.acquire(42)
        try f.writers.acquire(42)
        f.writers.release(42)
        #expect(try await f.failure(a.request(.begin), a.context) == .invalidRequest)
        f.writers.release(42)
        async let first = f.begin(a)
        async let second = f.begin(b)
        let (one, two) = try await (first, second)
        #expect(one.windowID == 42 && two.windowID == 43)
        #expect(throws: ServiceError.self) { try f.writers.acquire(42) }
        #expect(try await f.failure(samePID.request(.begin), samePID.context) == .invalidRequest)
        #expect(try await f.failure(a.request(.begin), a.context) == .invalidRequest)
        var wrong = a.context
        wrong.connectionID = b.connection
        #expect(try await f.failure(a.request(.press), wrong) == .noActiveSession)
        wrong = a.context
        wrong.app = samePID.app
        #expect(try await f.failure(a.request(.press), wrong) == .noActiveSession)
        wrong = a.context
        wrong.turn?.turnID = "different"
        #expect(try await f.failure(a.request(.press), wrong) == .noActiveSession)
        await f.sessions.close(a.id, connection: b.connection)
        _ = try await f.sessions.run(a.request(.press), a.context)
        await f.sessions.disconnect(a.connection)
        try f.checkReleased(a)
        #expect(try await f.failure(a.request(.observe), a.context) == .noActiveSession)
        _ = try await f.sessions.run(b.request(.press), b.context)
        await f.sessions.close(b.id, connection: b.connection)
        try f.checkReleased(b)
    }

    @Test func lateChangeCannotInvalidateAReplacementSession() async throws {
        let monitor = FakeLiveMonitor(changed: true)
        let f = LiveFixture(make: { monitor })
        let run = Run()
        let replacement = Run()
        try await f.begin(run)
        // Suspend in the monitor while a disconnect and immediate reconnect reuse the client UUID.
        await monitor.whenChecking {
            #expect(try await f.failure(run.request(.observe), run.context) == .noActiveSession)
            await f.sessions.disconnect(run.connection)
            _ = try await f.sessions.run(run.request(.begin), replacement.context)
            _ = try await f.sessions.run(run.request(.observe), replacement.context)
        }
        #expect(try await f.failure(run.request(.changed), run.context) == .userStoppedSession)
        _ = try await f.sessions.run(run.request(.press), replacement.context)
        #expect(await monitor.presses == [1])
        await f.sessions.disconnect(replacement.connection)
        try f.checkReleased(run)
    }

    @Test func lifecycleEventsOnlyStopMatchingSessions() async throws {
        let f = LiveFixture()
        let a = Run(), b = Run(43, session: "secondary")
        for event in [AgentActivityEvent.sessionEnded(a.app.ref), .turnEnded(conversationID: a.app.session)] {
            try await f.begin(a)
            try await f.begin(b)
            await f.sessions.handle(event)
            try f.checkReleased(a)
            #expect(try await f.failure(a.request(.observe), a.context) == .noActiveSession)
            _ = try await f.sessions.run(b.request(.press), b.context)
            await f.sessions.handle(.stoppedByUser)
            try f.checkReleased(b)
        }
    }

    @Test func takeoverAndHandbackDuringDispatchRevokeOnlyThatPID() async throws {
        let user = UserControl()
        let monitor = FakeLiveMonitor(beforePress: { user.begin(pid: 42); user.end() })
        let f = LiveFixture(user: user, make: { monitor })
        let a = Run(), b = Run(43, session: "secondary")
        try await f.begin(a)
        try await f.begin(b)
        #expect(try await f.failure(a.request(.press), a.context) == .userStoppedSession)
        #expect(await monitor.presses.isEmpty)
        try f.checkReleased(a)
        _ = try await f.sessions.run(b.request(.press), b.context)
        #expect(await monitor.presses == [1])
        await f.sessions.disconnect(b.connection)
    }

    @Test func expiredCommandNeverReachesInput() async throws {
        let monitor = FakeLiveMonitor()
        let f = LiveFixture(make: { monitor })
        let run = Run()
        try await f.begin(run)
        var expired = run.context
        expired.deadline = .distantPast
        #expect(try await f.failure(run.request(.press), expired) == .userStoppedSession)
        #expect(await monitor.presses.isEmpty)
        try f.checkReleased(run)
    }
}

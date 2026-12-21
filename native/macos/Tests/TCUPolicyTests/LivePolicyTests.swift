import Foundation
import Testing
import TCUProtocol
@testable import TCUPolicy

/// All gate calls below are sequential. Simulate permission, process and lock changes between calls.
private final class LivePolicyFixture: @unchecked Sendable {
    var permissions = TCUPermissionsStatus(accessibility: true, screenRecording: true)
    var locked = false
    var pid: Int32 = 42

    func engine() -> PolicyEngine {
        let environment = PolicyEngine.Environment(
            permissions: { self.permissions },
            screenLocked: { self.locked },
            resolve: { AppTarget(bundleIdentifier: $0, appPath: "/Fixture.app", displayName: "Fixture") },
            runningPID: { _ in self.pid },
            launch: { _, _ in Issue.record("Live commands must not launch an app"); return 0 },
            permissionsWindowOpen: { false },
            showPermissionsWindow: {})
        let engine = PolicyEngine(environment: environment, hub: AgentActivityHub())
        engine.userControl = UserControl()
        engine.screenUnlocker = { _ in Issue.record("Live commands must not unlock the screen"); return true }
        return engine
    }

    func gate(_ engine: PolicyEngine, type: String = TCULiveRequest.typeName,
              app: String = "test.live.fixture", turn: String = "turn") async throws -> RequestContext {
        var ctx = RequestContext(senderPID: 77, turn: TurnMetadata(sessionID: "conversation", turnID: turn))
        ctx.connectionID = UUID()
        let request = TCULiveRequest(app: app, session: UUID(), operation: .begin)
        return try await engine.gate(typeName: type, request: JSONEncoder().encode(request), context: ctx)
    }

    func refusal(_ engine: PolicyEngine, app: String = "test.live.fixture") async throws -> ServerErrorCode? {
        do { _ = try await gate(engine, app: app); return nil }
        catch let e as ServiceError { return e.code }
    }
}

@Suite struct LivePolicyTests {
    @Test func liveRequiresCurrentObservationAndNeverLaunches() async throws {
        let f = LivePolicyFixture()
        let engine = f.engine()
        #expect(try await f.refusal(engine) == .noActiveSession)
        #expect(engine.activeSessions.isEmpty)
        let snapshot = try await f.gate(engine, type: ComputerUseIPCAppGetSnapshotRequest.typeName)
        let app = try #require(snapshot.app)
        #expect(try await f.gate(engine).app == app)
        #expect(engine.canContinueLive(app: app, turn: "turn"))
        #expect(!engine.canContinueLive(app: app, turn: "other"))
        f.pid += 1
        #expect(try await f.refusal(engine) == .userStoppedSession)
        await engine.turnEnded(threadID: "conversation", turnID: "turn")
        #expect(!engine.canContinueLive(app: app, turn: "turn"))
        #expect(try await f.refusal(engine) == .turnEnded)
    }

    @Test func permissionsLockAndViewerAreRecheckedAtDispatch() async throws {
        let f = LivePolicyFixture()
        let engine = f.engine()
        let snapshot = try await f.gate(engine, type: ComputerUseIPCAppGetSnapshotRequest.typeName)
        let app = try #require(snapshot.app)
        f.permissions = TCUPermissionsStatus(accessibility: false, screenRecording: true)
        #expect(!engine.canContinueLive(app: app, turn: "turn"))
        // The first refusal in each turn prompts for permissions. Further refusals do not.
        #expect(try await f.refusal(engine) == .permissionsPending)
        f.permissions = TCUPermissionsStatus(accessibility: true, screenRecording: false)
        #expect(!engine.canContinueLive(app: app, turn: "turn"))
        #expect(try await f.refusal(engine) == .permissionsNotGranted)
        f.permissions = TCUPermissionsStatus(accessibility: true, screenRecording: true)
        f.locked = true
        #expect(!engine.canContinueLive(app: app, turn: "turn"))
        #expect(try await f.refusal(engine) == .screenLocked)
        f.locked = false
        engine.userControl.begin(pid: app.pid)
        #expect(!engine.canContinueLive(app: app, turn: "turn"))
        #expect(try await f.refusal(engine) == .userStoppedSession)
        engine.userControl.end()
        #expect(engine.canContinueLive(app: app, turn: "turn"))
        await engine.stopAgents()
        #expect(!engine.canContinueLive(app: app, turn: "turn"))
    }

    @Test func restrictedTargetsAreRejectedBeforeLiveAdmission() async throws {
        let f = LivePolicyFixture()
        let engine = f.engine()
        for bundle in ["com.apple.Safari", "com.google.Chrome", "com.apple.Terminal", "com.openai.codex", "com.apple.Passwords", "com.apple.SecurityAgent"] {
            #expect(try await f.refusal(engine, app: bundle) == .appNotAllowed)
        }
        #expect(engine.activeSessions.isEmpty)
    }
}

import Foundation
import TCUProtocol
import TCUPolicy

/// No user app, Accessibility, screen capture, network, display assertion or native consent UI.
/// Explicit synthetic callbacks prove the exact gate return/failure contract.
private final class Flags: @unchecked Sendable {
    private let lock = NSLock()
    private var _foreground: Int32? = 900
    private var _pid: Int32? = 4242
    private var _allowed = true
    private var _locked = false
    private var _calls = 0
    var foreground: Int32? { get { lock.withLock { _foreground } } set { lock.withLock { _foreground = newValue } } }
    var pid: Int32? { get { lock.withLock { _pid } } set { lock.withLock { _pid = newValue } } }
    var allowed: Bool { get { lock.withLock { _allowed } } set { lock.withLock { _allowed = newValue } } }
    var locked: Bool { get { lock.withLock { _locked } } set { lock.withLock { _locked = newValue } } }
    var calls: Int { lock.withLock { _calls } }
    func countReview() { lock.withLock { _calls += 1 } }
}
private let snapshot = ComputerUseIPCAppGetSnapshotRequest.typeName
private let perform = ComputerUseIPCAppPerformActionRequest.typeName
private let pid: Int32 = 4242
private let context = RequestContext(senderPID: 7, turn: TurnMetadata(sessionID: "spatial-smoke", turnID: "one"))
private let appData = Data(#"{"app":"Synthetic"}"#.utf8)
private let action = try! JSONEncoder().encode(ComputerUseIPCAppPerformActionRequest(app: "Synthetic", action: .type("SYNTHETIC_PRIVATE_TEXT")))
private func make(_ flags: Flags) -> PolicyEngine {
    let target = AppTarget(bundleIdentifier: "local.othermouse.smoke", appPath: "/synthetic/not-a-real-app", displayName: "Synthetic")
    let env = PolicyEngine.Environment(permissions: { TCUPermissionsStatus(accessibility: flags.allowed, screenRecording: flags.allowed) },
        screenLocked: { flags.locked }, resolve: { _ in target }, runningPID: { _ in flags.pid },
        launch: { _, _ in throw ServiceError(.unknownError, "Unexpected launch") },
        permissionsWindowOpen: { false }, showPermissionsWindow: {},
        frontmostPID: { flags.foreground })
    let engine = PolicyEngine(environment: env, hub: AgentActivityHub(), holdDisplayAwake: false)
    engine.userControl = UserControl()
    engine.yieldToForegroundUser = true
    engine.reviewSpatialIntent = true
    engine.reviewSpatialAction = { name, kind, _ in
        flags.countReview()
        return name == "Synthetic" && kind == "Type text into the app" && !kind.contains("SYNTHETIC_PRIVATE_TEXT")
    }
    return engine
}
private func denied(_ operation: () async throws -> RequestContext) async -> Bool {
    do { _ = try await operation(); return false }
    catch let err as ServiceError { return err.code == .userStoppedSession }
    catch { return false }
}
private func check(_ result: Bool, _ label: String) {
    guard result else { fatalError("FAIL: " + label) }
    print("PASS: " + label)
}
private func run() async throws {
    let flags = Flags()
    let engine = make(flags)
    func observe() async throws -> RequestContext { try await engine.gate(typeName: snapshot, request: appData, context: context) }
    func act(_ ctx: RequestContext = context) async throws -> RequestContext { try await engine.gate(typeName: perform, request: action, context: ctx) }
    flags.foreground = pid
    check(try await observe().app?.pid == pid, "foreground reads allowed")
    check(await denied { try await act() } && flags.calls == 0, "foreground actions refused before consent")
    flags.foreground = nil
    check(await denied { try await act() }, "unknown foreground fails closed")
    flags.foreground = 900
    check(try await act().app?.pid == pid && flags.calls == 1, "fresh explicit approval permits action, label redacted")
    check(try await act().app?.pid == pid && flags.calls == 2, "each subsequent action requires a new approval")
    let acted = try await act()
    flags.foreground = pid
    let priorCalls = flags.calls
    let observed = try await act(acted.forPostActionObservation())
    check(observed.app?.pid == pid && flags.calls == priorCalls, "post-action observation does not request another approval, even after foreground takeover")
    flags.foreground = 900
    flags.pid = 4243
    do {
        _ = try await act(acted.forPostActionObservation())
        fatalError("FAIL: post-action observation accepted replacement process")
    } catch let error as ServiceError {
        check(error.code == .invalidApp, "post-action observation refuses replacement process")
    }
    flags.pid = pid
    engine.reviewSpatialAction = { _, _, _ in false }
    check(await denied { try await act() }, "denied action refused")
    engine.reviewSpatialAction = nil
    check(await denied { try await act() }, "unavailable reviewer refused")
    engine.reviewSpatialAction = { _, _, _ in true }
    let expired = RequestContext(senderPID: 7, turn: context.turn, deadline: Date().addingTimeInterval(-1))
    check(await denied { try await act(expired) }, "expired action refused")
    engine.reviewSpatialAction = { _, _, _ in flags.foreground = pid; return true }
    check(await denied { try await act() }, "foreground takeover during review refused")
    flags.foreground = 900
    engine.reviewSpatialAction = { _, _, _ in flags.pid = 4243; return true }
    check(await denied { try await act() }, "replacement process during review refused")
    flags.pid = pid
    engine.reviewSpatialAction = { _, _, _ in flags.allowed = false; return true }
    check(await denied { try await act() }, "permissions lost during review refused")
    flags.allowed = true
    engine.reviewSpatialAction = { _, _, _ in flags.locked = true; return true }
    check(await denied { try await act() }, "screen lock during review refused")
    flags.locked = false
    engine.reviewSpatialAction = { _, _, _ in await engine.stopSession(conversation: "spatial-smoke", bundleID: "local.othermouse.smoke"); return true }
    check(await denied { try await act() }, "session ended during review refused")
    _ = try await observe()
    engine.reviewSpatialIntent = false
    engine.userControl.begin(pid: pid)
    let control = engine.userControl
    let takeover = Task { try? await Task.sleep(for: .milliseconds(150)); flags.foreground = pid; control.end() }
    check(await denied { try await act() }, "foreground takeover while waiting for viewer release refused")
    await takeover.value
    flags.foreground = 900
    check(try await act().app?.pid == pid, "fresh background action allowed after handback")
    engine.reviewSpatialIntent = true
    let live = try JSONEncoder().encode(TCULiveRequest(app: "Synthetic", session: UUID(), operation: .begin))
    check(await denied { try await engine.gate(typeName: TCULiveRequest.typeName, request: live, context: context) }, "live batching refused in review mode")
    await engine.endSessions { _ in true }
    print("PASS: 18 isolated policy assertions; no native actions dispatched")
}
try await run()

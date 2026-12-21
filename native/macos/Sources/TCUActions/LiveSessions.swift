import Foundation
import TCUPerception
import TCUProtocol

protocol LiveObserving: Sendable {
    func observe(pid: Int32, includeImage: Bool) async throws -> LiveFrame
    func changed(revision: String) async throws -> Bool
    func press(index: Int, revision: String, allowed: @Sendable () -> Bool) async throws
    func stop() async
}
extension LiveMonitor: LiveObserving {}

/// A connection owns a bounded run. The app's existing policy session remains the source of authority.
public actor LiveSessions: AgentActivityObserver {
    public typealias Valid = @Sendable (ResolvedApp, String) -> Bool
    private let valid: Valid
    private let makeMonitor: @Sendable () -> any LiveObserving
    private let hub: AgentActivityHub
    private let writers: AppWriters
    private let user: UserControl

    private final class Lease: @unchecked Sendable {
        let id: UUID
        let connection: UUID
        let turn: String
        let app: ResolvedApp
        let images: Bool
        let generation: UInt64
        let monitor: any LiveObserving
        private let lock = NSLock()
        private var revoked = false
        var active: Bool { lock.withLock { !revoked } }
        func revoke() { lock.withLock { revoked = true } }

        init(id: UUID, connection: UUID, turn: String, app: ResolvedApp, images: Bool,
             generation: UInt64, monitor: any LiveObserving) {
            self.id = id; self.connection = connection; self.turn = turn; self.app = app
            self.images = images; self.generation = generation; self.monitor = monitor
        }
    }

    private struct Session {
        let lease: Lease
        var deadline = ContinuousClock.now + .seconds(5)
        var frame: LiveFrame?
        var lastPress: String?
        var busy = false
    }

    private var sessions: [UUID: Session] = [:]
    private var watchdog: Task<Void, Never>?

    init(hub: AgentActivityHub, writers: AppWriters, user: UserControl, valid: @escaping Valid,
         makeMonitor: @escaping @Sendable () -> any LiveObserving) {
        self.hub = hub; self.writers = writers; self.user = user; self.valid = valid; self.makeMonitor = makeMonitor
    }

    public static func register(into router: RequestRouter, valid: @escaping Valid) -> LiveSessions {
        let runs = LiveSessions(hub: .shared, writers: .shared, user: .shared, valid: valid, makeMonitor: { LiveMonitor() })
        AgentActivityHub.shared.add(runs)
        WindowInk.register(into: router, valid: valid)
        router.register(TCULiveRequest.self) { try await runs.run($0, $1) }
        router.register(TCULiveCloseRequest.self) { request, ctx in
            await runs.close(request.session, connection: ctx.connectionID)
            return ComputerUseIPCEmptyResponse()
        }
        return runs
    }

    private nonisolated func allowed(_ lease: Lease) -> Bool {
        lease.active && user.generation(lease.app.pid) == lease.generation
            && !user.isControlling(lease.app.pid) && valid(lease.app, lease.turn)
    }

    private func expire() async {
        let expired = sessions.values.filter { $0.deadline <= .now || !allowed($0.lease) }
        for state in expired { await end(state.lease) }
    }

    func run(_ request: TCULiveRequest, _ ctx: RequestContext) async throws -> TCULiveResult {
        var timing = LiveTiming()
        guard let app = ctx.app, let connection = ctx.connectionID, let turn = ctx.turn?.turnID,
              app.session != nil else { throw ServiceError(.noActiveSession, "Observe the app in this turn first.") }
        let id = request.session
        if request.operation == .begin {
            guard sessions[id] == nil else { throw ServiceError(.invalidRequest, "Duplicate live session") }
            let lease = Lease(id: id, connection: connection, turn: turn, app: app, images: request.images == true,
                              generation: user.generation(app.pid), monitor: request.nativeButtons == true
                                  ? LiveMonitor(fastButton: Synth.pressLiveButton) : makeMonitor())
            guard allowed(lease) else { throw ServiceError(.userStoppedSession, "Live session interrupted") }
            try writers.acquire(app.pid, session: id)
            sessions[id] = Session(lease: lease)
            if watchdog == nil {
                watchdog = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                        await self?.expire()
                    }
                }
            }
            return TCULiveResult()
        }
        guard let state = sessions[id], state.lease.connection == connection, state.lease.app == app,
              state.lease.turn == turn, !state.busy else {
            throw ServiceError(.noActiveSession, "Live session expired or does not own this window.")
        }
        let lease = state.lease
        guard state.deadline > .now, allowed(lease) else {
            await end(lease)
            throw ServiceError(.userStoppedSession, "Live session interrupted or expired.")
        }
        timing.record("admission")
        sessions[id]?.busy = true
        sessions[id]?.deadline = .now + .seconds(5)
        defer { if sessions[id]?.lease === lease { sessions[id]?.busy = false } }
        var result = TCULiveResult()
        do {
            switch request.operation {
            case .begin: throw ServiceError(.invalidRequest, "Duplicate live session")
            case .observe:
                let frame = try await lease.monitor.observe(pid: app.pid, includeImage: lease.images)
                timing.record("observe")
                guard allowed(lease) else { throw ServiceError(.userStoppedSession, "Live session interrupted") }
                if request.previews == true {
                    guard lease.images else { throw ServiceError(.invalidRequest, "Enable window images for previews.") }
                    let displays = frame.displayContext()
                    let previews = try frame.previews(for: displays)
                    guard try await !lease.monitor.changed(revision: frame.revision),
                          sessions[id]?.lease === lease, allowed(lease) else {
                        throw ServiceError(.invalidRequest, "Window changed during preview.")
                    }
                    result.previews = previews
                    return result
                }
                sessions[id]?.frame = frame
                if request.displayContext == true { result.displays = frame.displayContext() }
                result.windowID = frame.windowID; result.revision = frame.revision
                result.fingerprint = frame.fingerprint; result.options = frame.options; result.image = frame.image
                var ref = app.ref; ref.windowID = frame.windowID
                await hub.post(.observed(ref))
                timing.record("observed")
            case .applePlan, .appleChoice:
                guard !lease.images, let goal = request.goal, let options = request.options,
                      let frame = state.frame else {
                    throw ServiceError(.invalidRequest, "Observe the window before requesting on-device selection.")
                }
                if request.operation == .appleChoice && !options.allSatisfy(frame.options.contains) {
                    throw ServiceError(.invalidRequest, "On-device choices must be visible.")
                }
                // Abstain on unavailability, malformed output or a model refusal. Never interpret prose.
                result.selected = try? await AppleChoice.decide(goal: goal, options: options,
                                                               multiple: request.operation == .applePlan)
                try Task.checkCancellation()
            case .advance:
                // One IPC round trip for an exact button. Keep each write interruptible by the host.
                guard !lease.images, let label = request.label, !label.isEmpty, label.count <= 160 else {
                    throw ServiceError(.invalidRequest, "Expected an exact label in AX-only mode.")
                }
                sessions[id]?.frame = nil
                let limit = ContinuousClock.now + .milliseconds(100)
                repeat {
                    try Task.checkCancellation()
                    guard allowed(lease) else { throw ServiceError(.userStoppedSession, "Live session interrupted") }
                    let frame = try await lease.monitor.observe(pid: app.pid, includeImage: false)
                    timing.record("observe")
                    if frame.fingerprint != state.lastPress, let i = frame.options.firstIndex(of: label),
                       frame.options.lastIndex(of: label) == i {
                        result.fingerprint = frame.fingerprint
                        if try await !dispatch(lease, frame, i, ctx) { result.rejectedBeforePress = true }
                        return result
                    }
                    try await Task.sleep(for: .milliseconds(8))
                } while ContinuousClock.now < limit
                result.rejectedBeforePress = true
            case .changed, .press:
                guard let frame = state.frame, request.revision == frame.revision else {
                    throw ServiceError(.invalidRequest, "Stale or consumed observation.")
                }
                if request.operation == .changed {
                    result.changed = try await lease.monitor.changed(revision: frame.revision)
                    guard sessions[id]?.lease === lease, allowed(lease) else { throw ServiceError(.userStoppedSession, "Live session interrupted") }
                    if result.changed == true { sessions[id]?.frame = nil }
                } else {
                    guard let i = request.index, frame.options.indices.contains(i), frame.options[i] == request.label,
                          frame.options.filter({ $0 == request.label }).count == 1 else {
                        throw ServiceError(.invalidRequest, "Missing or ambiguous live target.")
                    }
                    sessions[id]?.frame = nil
                    if try await !dispatch(lease, frame, i, ctx) { result.rejectedBeforePress = true }
                }
            }
            if request.operation != .press && !allowed(lease) {
                throw ServiceError(.userStoppedSession, "Live session interrupted")
            }
            timing.record("finish")
            return result
        } catch {
            await end(lease)
            throw error
        }
    }

    private func dispatch(_ lease: Lease, _ frame: LiveFrame, _ index: Int, _ ctx: RequestContext) async throws -> Bool {
        guard allowed(lease) else { throw ServiceError(.userStoppedSession, "Live session interrupted") }
        var timing = LiveTiming()
        let app = lease.app
        var ref = app.ref; ref.windowID = frame.windowID
        await hub.post(.willAct(ref, kind: "click", screenPoint: nil))
        timing.record("willAct")
        do {
            try await lease.monitor.press(index: index, revision: frame.revision) { [self] in
                !Task.isCancelled && (ctx.deadline ?? .distantFuture) > Date() && allowed(lease)
            }
        } catch LiveInvalidation.changedBeforePress {
            await hub.post(.actionFailed(ref, kind: "click"))
            guard allowed(lease) else { throw ServiceError(.userStoppedSession, "Live session interrupted") }
            return false
        } catch {
            await hub.post(.actionFailed(ref, kind: "click"))
            throw error
        }
        timing.record("press")
        await hub.post(.didAct(ref, kind: "click", screenPoint: nil))
        if sessions[lease.id]?.lease === lease { sessions[lease.id]?.lastPress = frame.fingerprint }
        timing.record("didAct")
        return true
    }

    private func end(_ lease: Lease) async {
        guard sessions[lease.id]?.lease === lease else { return }
        lease.revoke()
        sessions[lease.id] = nil
        if sessions.isEmpty { watchdog?.cancel(); watchdog = nil }
        await lease.monitor.stop()
        writers.release(lease.app.pid, session: lease.id)
    }

    func close(_ id: UUID, connection: UUID?) async {
        if let lease = sessions[id]?.lease, lease.connection == connection { await end(lease) }
    }

    public func disconnect(_ connection: UUID) async {
        for state in sessions.values where state.lease.connection == connection { await end(state.lease) }
    }

    public func handle(_ event: AgentActivityEvent) async {
        for state in sessions.values {
            let app = state.lease.app
            switch event {
            case .stoppedByUser: break
            case .sessionEnded(let ref) where ref.pid == app.pid && ref.session == app.session: break
            case .turnEnded(let name) where name == nil || name == app.session: break
            default: continue
            }
            await end(state.lease)
        }
    }
}

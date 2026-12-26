import Foundation
import TCUProtocol
import TCUPerception

public enum TCUActionsModule {
    /// Registers this target's request handlers. Called once by TCUService at startup.
    public static func register(into router: RequestRouter) {
        router.register(ComputerUseIPCAppPerformActionRequest.self) { [weak router] request, ctx in
            // The observation-only context must never be used to execute an action.
            guard !ctx.isPostActionObservation else {
                throw ServiceError(.invalidRequest, "Observation-only context cannot dispatch input.")
            }
            guard let app = ctx.app else {
                throw ServiceError(.runningApplicationNotFound, "Could not find a running application for '\(request.app)'.")
            }
            try AppWriters.shared.acquire(app.pid)
            defer { AppWriters.shared.release(app.pid) }
            do { try await Actions.perform(request.action, app: app) } catch {
                await AgentActivityHub.shared.post(.actionFailed(app.ref, kind: "perform"))
                throw error
            }
            return await result(after: request, app: app, context: ctx, router: router)
        }
    }

    static func result(after request: ComputerUseIPCAppPerformActionRequest, app: ResolvedApp,
                       context: RequestContext, router: RequestRouter?) async -> ComputerUseIPCActionResult {
        guard let mode = request.observe else { return ComputerUseIPCActionResult(app: app.ipcApp, snapshot: nil) }
        do {
            // Recheck the existing session after settling. A get-state request could
            // start a new session or relaunch an app the click just quit.
            try Task.checkCancellation()
            guard let gate = router?.gate else { throw ServiceError(.noActiveSession, "No policy gate") }
            let data = try JSONEncoder().encode(request)
            let checked = try await gate(ComputerUseIPCAppPerformActionRequest.typeName, data, context.forPostActionObservation())
            guard checked.app == app else { throw ServiceError(.invalidApp, "Target changed") }
            try Task.checkCancellation()
            let snapshot = try await TCUPerceptionModule.afterAction(checked, observe: mode)
            return ComputerUseIPCActionResult(app: app.ipcApp, snapshot: snapshot)
        } catch {
            return ComputerUseIPCActionResult(app: app.ipcApp, snapshot: nil,
                observationError: (error as? ServiceError)?.message ?? "Observation cancelled")
        }
    }

    /// Brings `pid` to the front the way FocusSession hands focus back (`causedByUser`); the service gives it to the
    /// policy target's focus guard, which has no SkyLight access of its own.
    public static func setFront(pid: Int32) -> Bool { SPI.setFront(pid: pid, options: 0x200 /* causedByUser */) }
}

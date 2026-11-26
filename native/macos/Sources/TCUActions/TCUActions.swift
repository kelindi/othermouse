import TCUProtocol
import TCUPerception

public enum TCUActionsModule {
    /// Registers this target's request handlers. Called once by TCUService at startup.
    public static func register(into router: RequestRouter) {
        router.register(ComputerUseIPCAppPerformActionRequest.self) { request, ctx in
            guard let app = ctx.app else {
                throw ServiceError(.runningApplicationNotFound, "Could not find a running application for '\(request.app)'.")
            }
            do { try await Actions.perform(request.action, app: app) } catch {
                await AgentActivityHub.shared.post(.actionFailed(app.ref, kind: "perform"))
                throw error
            }
            return ComputerUseIPCActionResult(app: app.ipcApp, snapshot: nil)
        }
    }

    /// Brings `pid` to the front the way FocusSession hands focus back (`causedByUser`); the service gives it to the
    /// policy target's focus guard, which has no SkyLight access of its own.
    public static func setFront(pid: Int32) -> Bool { SPI.setFront(pid: pid, options: 0x200 /* causedByUser */) }
}

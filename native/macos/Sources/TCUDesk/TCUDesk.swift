import AppKit
import TCUProtocol

/// Desks: headless virtual displays (private CGVirtualDisplay) that hold the windows of apps an agent launched, so
/// they never appear on the user's screen. Off by default (`DeskText.configKey` / `DeskText.environmentKey`).
public enum TCUDeskModule {
    /// `TCUDeskListRequest`, `TCUDeskMoveAppRequest` (not gated: the user's CLI).
    public static func register(into router: RequestRouter) {
        router.register(TCUDeskListRequest.self) { _, _ in await DeskManager.shared.status() }
        router.register(TCUDeskMoveAppRequest.self) { req, _ in try await DeskManager.shared.move(req.app, to: req.to) }
    }

    /// Service wiring (TCUPolicy calls it): app quits, display reconfiguration, wake, and service exit.
    @MainActor
    public static func start(isEnabled: @escaping @MainActor () -> Bool, setFront: (@Sendable (Int32) -> Bool)?,
                             onChange: @escaping @MainActor () -> Void) {
        let m = DeskManager.shared
        m.isEnabled = isEnabled
        m.onChange = onChange
        (m.driver as? LiveDeskDriver)?.setFront = setFront
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
            guard let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier else { return }
            MainActor.assumeIsolated { DeskManager.shared.appTerminated(pid: pid) }
        }
        // Desks survive sleep, but the arrangement may not: check after waking.
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { DeskManager.shared.displaysChanged() }
            }
        }
        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            guard !flags.contains(.beginConfigurationFlag) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { DeskManager.shared.displaysChanged() }
            }
        }, nil)
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DeskManager.shared.releaseAll() }
        }
    }
}

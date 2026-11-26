import Foundation
import TCUProtocol

/// Agent cursor, lens, banner.
public enum TCUOverlayModule {
    /// Registers this target's request handlers. Called once by TCUService at startup.
    /// The overlay has no requests; it only observes agent activity.
    public static func register(into router: RequestRouter) {
        AgentActivityHub.shared.add(AgentOverlay.shared)
        NotificationCenter.default.addObserver(forName: ConfigFile.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AgentOverlay.shared.configChanged() }
        }
    }
}

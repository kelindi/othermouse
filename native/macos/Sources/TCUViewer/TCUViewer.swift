import AppKit
import TCUOverlay
import TCUProtocol

/// PiP viewer (`TCUViewerRequest`) and system-audio recording.
public enum TCUViewerModule {
    /// Registers this target's request handlers. Called once by TCUService at startup.
    public static func register(into router: RequestRouter, revealTab: @escaping @Sendable (Int32, UUID) async -> Bool = { _, _ in false }) {
        AgentActivityHub.shared.add(ViewerController.shared)
        NotificationCenter.default.addObserver(forName: ConfigFile.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ViewerController.shared.configChanged() }
        }
        router.register(TCUBrowserPreviewRequest.self) { req, ctx in
            if let session = ctx.turn?.conversationID {
                await ViewerController.shared.preview(req, host: ctx.senderPID, session: session, reveal: revealTab)
            }
            return ComputerUseIPCEmptyResponse()
        }
        router.register(TCUViewerRequest.self) { req, ctx in
            let app = ctx.app?.ref ?? req.app.flatMap(runningApp)
            var target = app
            if target?.session == nil { target?.session = ctx.turn?.conversationID }
            await ViewerController.shared.request(mode: req.mode, app: target)
            return ComputerUseIPCEmptyResponse()
        }
        router.register(ComputerUseIPCStartAudioRecordingRequest.self) { req, _ in
            try await AudioRecorder.shared.start(maxDurationMilliseconds: req.maxDurationMilliseconds)
            return ComputerUseIPCEmptyResponse()
        }
        router.register(ComputerUseIPCStopAudioRecordingRequest.self) { _, _ in
            ComputerUseIPCAudio(url: try await AudioRecorder.shared.stop())
        }
    }

    /// `TCUService --overlay-demo` (Tests/TCUOverlayTests/LIVE.md). TCUService calls it after every module
    /// registered (the overlay's observer must exist) and before the IPC server starts, so the demo never serves.
    @MainActor public static func runOverlayDemo() -> Never { OverlayDemo.run() }

    /// `--ui-demo glance`: the glance chip and the expanded viewer, offscreen (needs `TCU_UI_DEMO_OUT`).
    @MainActor public static func glanceDemo(out: URL?) { if let out { ViewerPanel.demoSnapshot(to: out) } }

    /// `--ui-demo desk`: the desk viewer's states (idle, hover, controlling, here, several windows, smallest), light
    /// and dark, offscreen (needs `TCU_UI_DEMO_OUT`).
    @MainActor public static func deskDemo(out: URL?) {
        guard let out else { return }
        let look = NSApp.appearance
        for dark in [false, true] { ViewerPanel.deskDemo(to: out, dark: dark) }
        NSApp.appearance = look
    }

    /// Bundle id, display name or app path → running app (used when the gate did not resolve `app`).
    static func runningApp(_ s: String) -> AppRef? {
        let app = NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == s || $0.localizedName == s || $0.bundleURL?.path == s
        }
        guard let app, let id = app.bundleIdentifier else { return nil }
        return AppRef(pid: app.processIdentifier, bundleIdentifier: id)
    }
}

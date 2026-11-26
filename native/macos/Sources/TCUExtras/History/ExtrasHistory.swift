import AppKit
import TCUPolicy
import TCUProtocol

/// Computer History requests and the status-item menu state.
enum ExtrasHistory {
    static func register(into router: RequestRouter) {
        let h = { @MainActor in HistoryService.shared }
        // Turning Computer History on over IPC is an agent asking: the user confirms on a native card, deny by default.
        // The status menu starts it directly (that click is the user's).
        router.register(ComputerUseIPCHistoryStartRequest.self) { _, ctx in
            if await MainActor.run(body: { h().currentState }) == .stopped {
                let ok = await Consent.recording("Computer History", detail: "It keeps recording the apps and windows you use, "
                    + "your clicks, shortcuts, typed text and on-screen text, until you turn it off from the menu bar.",
                    pid: ctx.senderPID, deadline: ctx.deadline)
                guard ok else { throw ServiceError(.unknownError, "The user did not allow Computer History to start.") }
            }
            return await MainActor.run { h().start() }
        }
        router.register(ComputerUseIPCHistoryStopRequest.self) { _, _ in await MainActor.run { h().stop() } }
        router.register(ComputerUseIPCHistoryStatusRequest.self) { _, _ in await MainActor.run { h().status() } }
        router.register(ComputerUseIPCHistoryPauseRequest.self) { req, _ in try await MainActor.run { try h().pause(req.duration) } }
        router.register(ComputerUseIPCHistoryResumeRequest.self) { _, _ in try await MainActor.run { try h().resume() } }
        router.register(ComputerUseIPCHistoryGetSettingsRequest.self) { _, _ in await MainActor.run { h().settings } }
        router.register(ComputerUseIPCHistoryUpdateSettingsRequest.self) { req, _ in
            await MainActor.run { h().updateSettings(req.settings) }
        }
        router.register(ComputerUseIPCHistoryUpdateObservationPolicyRequest.self) { req, _ in
            let rule = req.target
            guard (rule.scope == .app && rule.bundleID?.isEmpty == false) || (rule.scope == .url && rule.urlDomain?.isEmpty == false) else {
                throw ServiceError(.invalidRequest, "Invalid ComputerUseIPCHistoryUpdateObservationPolicyRequest: an app rule needs bundleID and a url rule needs urlDomain")
            }
            return await MainActor.run { h().updatePolicy(rule, observe: req.observe) }
        }
        router.register(ComputerUseIPCHistoryClearRequest.self) { req, _ in
            try await MainActor.run { try h().clear(req) }
            return ComputerUseIPCEmptyResponse()
        }
        router.register(ComputerUseIPCStatusItemMenuStateRequest.self) { _, _ in
            await MainActor.run { HistoryStatusMenu.state() }
        }
        // Picks recording back up after a restart once the main run loop is going; closes the open segment on quit.
        Task { @MainActor in
            HistoryService.shared.source = LiveEventSource.shared
            HistoryService.shared.restore()
            _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { HistoryService.shared.shutdown() }
            }
        }
    }
}

/// Keeps the driver alive while Computer History or Record & Replay is recording.
public enum ExtrasKeepAlive {
    nonisolated(unsafe) public private(set) static var isRecording = false
    @MainActor static func update() {
        isRecording = HistoryService.shared.currentState == .running || RecordReplayService.shared.status().isRecording
    }
}

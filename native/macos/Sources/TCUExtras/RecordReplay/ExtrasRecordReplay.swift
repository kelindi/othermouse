import AppKit
import TCUPolicy
import TCUProtocol

/// Record & Replay requests.
enum ExtrasRecordReplay {
    static func register(into router: RequestRouter) {
        router.register(ComputerUseIPCEventStreamStartRequest.self) { _, _ in await MainActor.run { RecordReplayService.shared.start() } }
        router.register(ComputerUseIPCEventStreamStatusRequest.self) { _, _ in await MainActor.run { RecordReplayService.shared.status() } }
        router.register(ComputerUseIPCEventStreamStopRequest.self) { req, _ in
            await MainActor.run { RecordReplayService.shared.stop(req.reason) }
        }
        Task { @MainActor in
            _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { _ = RecordReplayService.shared.stop(.serviceTerminated) }
            }
        }
    }
}

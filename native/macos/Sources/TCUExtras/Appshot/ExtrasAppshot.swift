import AppKit
import TCUPolicy
import TCUProtocol

// Appshot: capture an app window's AX text and screenshot into
// `~/.tcu/appshots/<requestID>/{state.txt,screenshot.png}`, play a shutter sound, shrink the window snapshot
// into a corner, and copy the folder path. Triggers: both ⌘ keys together, `tcu appshot`, or the IPC pair below.

// MARK: Wire types (struct names are the requestType strings)

struct ComputerUseIPCAppStartCaptureAnimationRect: Codable, Sendable, Equatable {
    var x: Double, y: Double, width: Double, height: Double
}

struct ComputerUseIPCAppStartCaptureAnimationColor: Codable, Sendable, Equatable {
    var red: Int, green: Int, blue: Int
}

struct ComputerUseIPCAppStartCaptureAnimationDisplay: Codable, Sendable, Equatable {
    var id: Int
    var bounds: ComputerUseIPCAppStartCaptureAnimationRect
    var workArea: ComputerUseIPCAppStartCaptureAnimationRect
    var scaleFactor: Double
}

struct ComputerUseIPCAppStartCaptureAnimationTarget: Codable, Sendable, Equatable {
    enum PresentationStyle: String, Codable, Sendable { case standard, quickChat = "quick_chat" }
    /// Global screen points, top-left origin.
    var destinationFrame: ComputerUseIPCAppStartCaptureAnimationRect
    var destinationCornerRadius: Double?
    var destinationBackgroundColor: ComputerUseIPCAppStartCaptureAnimationColor?
    var destinationPrimaryTextColor: ComputerUseIPCAppStartCaptureAnimationColor?
    var presentationStyle: PresentationStyle
    var display: ComputerUseIPCAppStartCaptureAnimationDisplay
}

struct ComputerUseIPCAppStartCaptureResponse: Codable, Sendable, Equatable {
    enum Result: String, Codable, Sendable { case started, appshotPermissionsAbandoned = "appshot_permissions_abandoned" }
    enum PermissionGrantState: String, Codable, Sendable {
        case noneGranted = "none_granted", accessibilityGranted = "accessibility_granted"
        case screenRecordingGranted = "screen_recording_granted", bothGranted = "both_granted"
    }
    var result: Result
    var animationDuration: Double?
    var transitionSnapshotHeight: Double?
    var transitionSpringResponse: Double?
    var transitionSpringDampingFraction: Double?
    var permissionGrantState: PermissionGrantState?
}

struct ComputerUseIPCAppStartCaptureRequest: TCURequest {
    typealias Response = ComputerUseIPCAppStartCaptureResponse
    /// Name, bundle id or path; empty = the frontmost app Computer Use may target.
    var app: String
    var requestID: String
    var permissionRequestID: String
    var animationTarget: ComputerUseIPCAppStartCaptureAnimationTarget?
    /// 1 = initial, 2 = reliable final frame.
    var version: Int
}

struct ComputerUseIPCCaptureUpdate: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable { case axText = "ax_text", completed, failed, metadata, screenshot }
    enum FailureReason: String, Codable, Sendable {
        case blockedByPolicy = "blocked_by_policy", screenshotCaptureFailed = "screenshot_capture_failed"
        case unknownCaptureFailed = "unknown_capture_failed"
    }
    var type: Kind
    var app: ComputerUseIPCApp
    var text: String?
    var screenshot: ComputerUseIPCScreenshot?
    var transitionSnapshotURL: URL?
    var failureReason: FailureReason?

    init(_ type: Kind, app: ComputerUseIPCApp, text: String? = nil, screenshot: ComputerUseIPCScreenshot? = nil,
         transitionSnapshotURL: URL? = nil, failureReason: FailureReason? = nil) {
        self.type = type; self.app = app; self.text = text; self.screenshot = screenshot
        self.transitionSnapshotURL = transitionSnapshotURL; self.failureReason = failureReason
    }
}

struct ComputerUseIPCAppNextCaptureUpdateRequest: TCURequest {
    typealias Response = ComputerUseIPCCaptureUpdate
    var requestID: String
}

// MARK: Handlers

enum ExtrasAppshot {
    static let animationDuration = 0.45
    static let springResponse = 0.45
    static let springDamping = 0.85

    static func register(into router: RequestRouter) {
        router.register(ComputerUseIPCAppStartCaptureRequest.self) { req, _ in try await start(req) }
        router.register(ComputerUseIPCAppNextCaptureUpdateRequest.self) { req, _ in
            try await AppshotUpdates.shared.next(req.requestID, timeout: 30)
        }
        // The double-⌘ gesture belongs to the service process only (not tests, not TCUClient).
        if Bundle.main.bundleIdentifier == "com.othermouse.app" {
            MainActor.assumeIsolated { AppshotHotkey.install() }
            // Retry on return from Settings if access changed during onboarding.
            NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                   object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { AppshotHotkey.install() }
            }
        }
    }

    static func start(_ req: ComputerUseIPCAppStartCaptureRequest) async throws -> ComputerUseIPCAppStartCaptureResponse {
        guard Appshot.isValidRequestID(req.requestID) else {
            throw ServiceError(.invalidRequest, "Invalid ComputerUseIPCAppStartCaptureRequest: requestID must be 1-128 letters, digits, '-' or '_'")
        }
        let perms = await PermissionsWindowController.status()
        guard perms.accessibility && perms.screenRecording else {
            await PermissionsWindowController.shared.show()
            return ComputerUseIPCAppStartCaptureResponse(result: .appshotPermissionsAbandoned,
                                                         permissionGrantState: Appshot.grantState(perms))
        }
        let target = try Appshot.target(req.app)
        await AppshotUpdates.shared.open(req.requestID)
        Task {
            await Appshot.capture(target, requestID: req.requestID, animationTarget: req.animationTarget) { update in
                await AppshotUpdates.shared.push(update, for: req.requestID)
            }
        }
        return ComputerUseIPCAppStartCaptureResponse(result: .started, animationDuration: animationDuration,
                                                     transitionSpringResponse: springResponse,
                                                     transitionSpringDampingFraction: springDamping,
                                                     permissionGrantState: .bothGranted)
    }
}

/// Per-request update queues for the NextCaptureUpdate long poll. A queue is dropped once its final update
/// (completed/failed) has been handed out.
actor AppshotUpdates {
    static let shared = AppshotUpdates()
    private var queues: [String: [ComputerUseIPCCaptureUpdate]] = [:]

    func open(_ id: String) { queues[id] = queues[id] ?? [] }
    func push(_ update: ComputerUseIPCCaptureUpdate, for id: String) { queues[id]?.append(update) }

    // 50 ms polling inside the long poll; continuations if appshots ever become hot.
    func next(_ id: String, timeout: TimeInterval) async throws -> ComputerUseIPCCaptureUpdate {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            guard let queue = queues[id] else {
                throw ServiceError(.invalidRequest, "Invalid ComputerUseIPCAppNextCaptureUpdateRequest: unknown requestID \(id)")
            }
            if let first = queue.first {
                queues[id]?.removeFirst()
                if first.type == .completed || first.type == .failed { queues[id] = nil }
                return first
            }
            if Date() >= deadline { throw ServiceError(.requestDeadlineExceeded, "Request deadline exceeded") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

/// Both ⌘ keys down together (and nothing else) → Appshot of the frontmost allowed app.
@MainActor
enum AppshotHotkey {
    nonisolated(unsafe) static var tap: CFMachPort?
    nonisolated(unsafe) static var bothDown = false
    nonisolated static let leftCommand: UInt64 = 0x08    // NX_DEVICELCMDKEYMASK
    nonisolated static let rightCommand: UInt64 = 0x10   // NX_DEVICERCMDKEYMASK

    /// True on the transition into "both command keys down, no other modifier".
    nonisolated static func isChord(_ flags: UInt64) -> Bool {
        let others: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]
        return flags & leftCommand != 0 && flags & rightCommand != 0 && CGEventFlags(rawValue: flags).intersection(others).isEmpty
    }

    static func install() {
        // Even a flags-only tap can trigger the Keystroke Receiving prompt at first launch.
        // This optional shortcut must never request additional access.
        guard tap == nil, CGPreflightListenEventAccess() else { return }
        let mask = CGEventMask(1) << CGEventType.flagsChanged.rawValue
        let callback: CGEventTapCallBack = { _, type, event, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = AppshotHotkey.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            let both = AppshotHotkey.isChord(event.flags.rawValue)
            if both && !AppshotHotkey.bothDown && event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) {
                Task { await Appshot.captureFromGesture() }
            }
            AppshotHotkey.bothDown = both
            return Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                           eventsOfInterest: mask, callback: callback, userInfo: nil) else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0), .commonModes)
        tap = port
    }
}

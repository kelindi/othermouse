import CoreGraphics
import Foundation

// Core messages. Struct names ARE the wire `requestType` strings.
// Encoding: synthesized Codable; Date = seconds since 2001-01-01 (default strategy);
// CGPoint = [x, y]; payload enums are externally tagged with `_0` for unlabeled values.

public struct ComputerUseIPCEmptyResponse: Codable, Sendable { public init() {} }

public struct ComputerUseIPCApp: Codable, Sendable, Equatable {
    public var pid: Int32
    public var bundleIdentifier: String
    public var appPath: String?
    public init(pid: Int32, bundleIdentifier: String, appPath: String?) {
        self.pid = pid; self.bundleIdentifier = bundleIdentifier; self.appPath = appPath
    }
}

public struct ComputerUseIPCDiscoveredApp: Codable, Sendable, Equatable {
    public var displayName: String
    public var bundleIdentifier: String
    public var appPath: String?
    public var lastUsedDate: Date?
    public var useCount: Int?
    public var isRunning: Bool
    public var isFrontmost: Bool
    public init(displayName: String, bundleIdentifier: String, appPath: String?, lastUsedDate: Date?,
                useCount: Int?, isRunning: Bool, isFrontmost: Bool) {
        self.displayName = displayName; self.bundleIdentifier = bundleIdentifier; self.appPath = appPath
        self.lastUsedDate = lastUsedDate; self.useCount = useCount; self.isRunning = isRunning
        self.isFrontmost = isFrontmost
    }
}

public struct ComputerUseIPCListAppsRequest: TCURequest {
    public typealias Response = [ComputerUseIPCDiscoveredApp]
    public init() {}
}

public enum ComputerUseIPCAppPolicyDecision: String, Codable, Sendable { case allowed, denied, forbidden }

public struct ComputerUseIPCTargetDescriptor: Codable, Sendable, Equatable {
    public var bundleIdentifier: String
    public var displayName: String
    public var appPath: String
    public init(bundleIdentifier: String, displayName: String, appPath: String) {
        self.bundleIdentifier = bundleIdentifier; self.displayName = displayName; self.appPath = appPath
    }
}

public struct ComputerUseIPCAppPolicyResult: Codable, Sendable, Equatable {
    public var decision: ComputerUseIPCAppPolicyDecision
    public var target: ComputerUseIPCTargetDescriptor
    /// Why a `forbidden` target is forbidden when it is not the static list (the app hosting the agent).
    public var reason: String?
    public init(decision: ComputerUseIPCAppPolicyDecision, target: ComputerUseIPCTargetDescriptor, reason: String? = nil) {
        self.decision = decision; self.target = target; self.reason = reason
    }
}

public struct ComputerUseIPCAppPolicyRequest: TCURequest {
    public typealias Response = ComputerUseIPCAppPolicyResult
    public var app: String
    public init(app: String) { self.app = app }
}

public struct ComputerUseIPCScreenshot: Codable, Sendable, Equatable {
    /// `file://` URL of a PNG written by the service.
    public var url: URL
    public var mimeType: String
    public init(url: URL, mimeType: String) { self.url = url; self.mimeType = mimeType }
}

public struct ComputerUseIPCSnapshot: Codable, Sendable, Equatable {
    public var text: String
    public var screenshot: ComputerUseIPCScreenshot?
    public init(text: String, screenshot: ComputerUseIPCScreenshot?) { self.text = text; self.screenshot = screenshot }
}

public struct ComputerUseIPCSnapshotResult: Codable, Sendable, Equatable {
    public var app: ComputerUseIPCApp
    public var snapshot: ComputerUseIPCSnapshot
    public var appSpecificInstructions: String?
    public init(app: ComputerUseIPCApp, snapshot: ComputerUseIPCSnapshot, appSpecificInstructions: String?) {
        self.app = app; self.snapshot = snapshot; self.appSpecificInstructions = appSpecificInstructions
    }
}

public struct ComputerUseIPCActionResult: Codable, Sendable, Equatable {
    public var app: ComputerUseIPCApp
    public var snapshot: ComputerUseIPCSnapshot?
    /// A read failure after dispatch must never turn a successful action into a retryable error.
    public var observationError: String?
    public init(app: ComputerUseIPCApp, snapshot: ComputerUseIPCSnapshot?, observationError: String? = nil) {
        self.app = app; self.snapshot = snapshot; self.observationError = observationError
    }
}

public struct ComputerUseIPCAppStartRequest: TCURequest {
    public typealias Response = ComputerUseIPCSnapshotResult
    public var app: String
    public init(app: String) { self.app = app }
}

public struct ComputerUseIPCAppStopRequest: TCURequest {
    public typealias Response = ComputerUseIPCEmptyResponse
    public var app: String
    public init(app: String) { self.app = app }
}

public struct ComputerUseIPCAppModifyRequest: TCURequest {
    public typealias Response = ComputerUseIPCEmptyResponse
    public enum Modification: String, Codable, Sendable { case activate, deactivate }
    public var app: String
    public var modification: Modification
    public init(app: String, modification: Modification) { self.app = app; self.modification = modification }
}

public struct ComputerUseIPCAppGetSnapshotRequest: TCURequest {
    public typealias Response = ComputerUseIPCSnapshotResult
    public var app: String
    public var disableDiff: Bool
    public init(app: String, disableDiff: Bool) { self.app = app; self.disableDiff = disableDiff }
}

public enum ComputerUseIPCLocationSpecifier: Codable, Sendable, Equatable {
    /// Screenshot pixel coordinates of the app's window.
    case coordinate(CGPoint)
    /// Element index from the latest rendered tree, sent as a decimal string.
    case elementID(String)
}

public enum ComputerUseIPCPasteFormat: String, Codable, Sendable { case text, md, html }
public enum ComputerUseIPCTextSelection: String, Codable, Sendable {
    case text, cursorBefore = "cursor_before", cursorAfter = "cursor_after"
}
public enum ComputerUseIPCScrollDirection: String, Codable, Sendable { case up, down, left, right }

public enum ComputerUseIPCAction: Codable, Sendable, Equatable {
    /// mouseButton: 0 left, 1 right, 2 middle. duration: seconds to hold each press. key: chord held throughout.
    case click(at: ComputerUseIPCLocationSpecifier, mouseButton: Int, clickCount: Int, duration: Double?, key: String?)
    case performSecondaryAction(elementID: String, action: String)
    case setValue(elementID: String, value: String)
    case selectText(elementID: String, text: String, prefix: String?, suffix: String?, selection: ComputerUseIPCTextSelection)
    case scroll(at: ComputerUseIPCLocationSpecifier, direction: ComputerUseIPCScrollDirection, pages: Double)
    case drag(from: CGPoint, to: CGPoint)
    /// xdotool-style key chord, optional hold in seconds.
    case pressKey(String, duration: Double?)
    case type(String)
    case paste(text: String, format: ComputerUseIPCPasteFormat)
}

public struct ComputerUseIPCAppPerformActionRequest: TCURequest {
    public typealias Response = ComputerUseIPCActionResult
    public var app: String
    public var action: ComputerUseIPCAction
    public enum Observation: String, Codable, Sendable { case ax, both }
    public var observe: Observation?
    public init(app: String, action: ComputerUseIPCAction, observe: Observation? = nil) {
        self.app = app; self.action = action; self.observe = observe
    }
}

public struct ComputerUseIPCAudio: Codable, Sendable, Equatable {
    public var url: URL
    public init(url: URL) { self.url = url }
}

public struct ComputerUseIPCStartAudioRecordingRequest: TCURequest {
    public typealias Response = ComputerUseIPCEmptyResponse
    public var maxDurationMilliseconds: Int?
    public init(maxDurationMilliseconds: Int?) { self.maxDurationMilliseconds = maxDurationMilliseconds }
}

public struct ComputerUseIPCStopAudioRecordingRequest: TCURequest {
    public typealias Response = ComputerUseIPCAudio
    public init() {}
}

public struct ComputerUseIPCFrontmostWindow: Codable, Sendable, Equatable {
    public var bundleIdentifier: String
    public var name: String
    public var windowTitle: String?
    public init(bundleIdentifier: String, name: String, windowTitle: String?) {
        self.bundleIdentifier = bundleIdentifier; self.name = name; self.windowTitle = windowTitle
    }
}

public struct ComputerUseIPCFrontmostWindowRequest: TCURequest {
    public typealias Response = ComputerUseIPCFrontmostWindow
    public init() {}
}

public struct ComputerUseIPCTurnEndedRequest: TCURequest {
    public typealias Response = ComputerUseIPCEmptyResponse
    public var threadID: String
    public var turnID: String?
    /// The host's idle fallback ended the turn; an idle end never clears an Esc stop.
    public var idle: Bool?
    public init(threadID: String, turnID: String?, idle: Bool? = nil) {
        self.threadID = threadID; self.turnID = turnID; self.idle = idle
    }
}

// MARK: TCU requests

public struct TCUPermissionsStatusRequest: TCURequest {
    public typealias Response = TCUPermissionsStatus
    /// When true and something is missing, the service shows its permissions window.
    public var prompt: Bool
    public init(prompt: Bool) { self.prompt = prompt }
}

public struct TCUPermissionsStatus: Codable, Sendable, Equatable {
    public var accessibility: Bool
    public var screenRecording: Bool
    public init(accessibility: Bool, screenRecording: Bool) {
        self.accessibility = accessibility; self.screenRecording = screenRecording
    }
}

/// Local, turn-scoped browser card. A nil frame retires a closed tab.
public struct TCUBrowserPreviewRequest: TCURequest {
    public typealias Response = ComputerUseIPCEmptyResponse
    public let ticket: UUID
    public let name: String
    public let data: Data?
}

public struct TCUViewerRequest: TCURequest {
    public typealias Response = ComputerUseIPCEmptyResponse
    public enum Mode: String, Codable, Sendable { case show, hide, auto }
    public var app: String?
    public var mode: Mode
    public init(app: String?, mode: Mode) { self.app = app; self.mode = mode }
}

/// `tcu settings`: shows the service's Settings window. Not gated.
public struct TCUShowSettingsRequest: TCURequest {
    public typealias Response = ComputerUseIPCEmptyResponse
    public init() {}
}


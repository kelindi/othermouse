import CoreGraphics
import Foundation

/// Every user- and model-visible string of desks: each agent's own headless virtual display, holding the windows of the
/// apps it launched ("Calculator is on Claude's desk"; TCUDesk).
public enum DeskText {
    /// What one desk is called in menus and messages.
    public static let noun = "Desk"
    /// `~/.tcu/config.json` key: `{"<configKey>": {"enabled": true}}`.
    public static let configKey = "desks"
    // Settings and onboarding: the feature in plain words.
    public static let settingTitle = "Desks"
    public static let settingOn = "Apps an agent opens stay off your screen. A small live view shows them."
    public static let settingOff = "Apps an agent opens appear on your screen, behind your windows."
    public static let onboardingTitle = "Give agents a desk"
    public static let onboardingLine = "A place for the apps your agents open, off your screen."
    public static let onboardingPoints = [
        "Agents’ apps open on a hidden desk, not on your screen.",
        "A small preview in the corner shows what they’re doing.",
        "Click the preview to step in, or bring the app over.",
    ]
    /// `TCUClient <cliCommand> [list | here <app> | back <app>]`.
    public static let cliCommand = "desks"
    /// Environment override: `1` on, `0` off, whatever the config says.
    public static let environmentKey = "TCU_DESKS"
    /// The virtual display's name (System Settings > Displays, while it exists).
    public static func displayName(slot: Int) -> String { "Other Mouse \(noun) \(slot)" }
    public static func bringHere(_ app: String) -> String { "Bring \(app) Here" }
    public static func sendBack(_ app: String) -> String { "Send \(app) to Its \(noun)" }
    public static func moveFailed(_ app: String) -> String { "Couldn’t bring \(app) here. Try again from the menu bar." }
    public static func notOnDesk(_ app: String) -> String { "\(app) is not on a \(noun.lowercased())." }

    // The viewer (TCUViewer): short labels in its toolbar, full sentences in tooltips and for VoiceOver.
    public static let bringHereShort = "Bring here"
    public static let sendBackShort = "Send back"
    public static func bringHereHelp(_ app: String) -> String { "Bring \(app) to your screen" }
    public static func sendBackHelp(_ app: String) -> String { "Send \(app) back to its \(noun.lowercased())" }
    /// The viewer's footer: stepping in to use the app from the viewer, without moving it to the user's screen. Longest
    /// first; the footer shows the longest that fits.
    public static let useIt = ["Click to control", "Control", "Use"]
    public static let inControl = ["You’re in control · Esc to release", "Esc to release", "Esc"]
    public static func useItHelp(_ app: String) -> String {
        "Your clicks and typing go to \(app) on its \(noun.lowercased()), without moving it to your screen. Esc to give it back."
    }
    public static func inControlHelp(_ app: String) -> String {
        "You’re using \(app) on its \(noun.lowercased()); the agent waits. Press Esc, move the pointer away or click here to give it back."
    }
    public static func controlling(_ app: String) -> String { "You’re in control of \(app). Press Esc to hand it back." }
    /// The agent's action waited for the user, who is still controlling the app in the viewer.
    public static func userIsControlling(_ app: String) -> String {
        "The user is using \(app) on your \(noun.lowercased()) right now (through the viewer). Wait a moment, then try again."
    }
}

/// The user stepping in: a desk app the user is driving through the viewer (TCUViewer). While it is set, agents'
/// actions on that app wait in the gate (TCUPolicy) and Esc releases the viewer. Process-local, any thread.
public final class UserControl: @unchecked Sendable {
    public static let shared = UserControl()
    private let lock = NSLock()
    private var pid: Int32?

    public init() {}

    public var controllingPID: Int32? { lock.withLock { pid } }
    public var isControlling: Bool { controllingPID != nil }
    public func isControlling(_ pid: Int32) -> Bool { controllingPID == pid }

    private var takeover: [Int32: UInt64] = [:]
    public func generation(_ pid: Int32) -> UInt64 { lock.withLock { takeover[pid] ?? 0 } }
    public func begin(pid: Int32) {
        lock.withLock {
            self.pid = pid
            takeover[pid, default: 0] &+= 1
        }
    }
    public func end() { lock.withLock { pid = nil } }

    /// Waits while the user controls `pid`, polling every `step` seconds, until `deadline`. True once released (or it
    /// never was controlled), false when the user still has it at the deadline.
    public func waitUntilReleased(_ pid: Int32, deadline: Date, step: TimeInterval = 0.1) async -> Bool {
        while isControlling(pid) {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: UInt64(step * 1e9))
        }
        return true
    }
}

/// How any target recognizes a desk's display: the stable vendor/product every desk is created with (the serial is
/// the slot). Lives here so the overlay can tell desks apart without depending on TCUDesk.
public enum DeskDisplay {
    public static let vendorID: UInt32 = 0x4F4D   // "OM"
    public static let productID: UInt32 = 0x444B  // "DK"

    public static func isDesk(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == vendorID && CGDisplayModelNumber(id) == productID
    }

    /// The display under a global top-left point, if any.
    public static func display(at p: CGPoint) -> CGDirectDisplayID? {
        var id: CGDirectDisplayID = 0, n: UInt32 = 0
        return CGGetDisplaysWithPoint(p, 1, &id, &n) == .success && n > 0 ? id : nil
    }

    public static func contains(_ p: CGPoint) -> Bool { display(at: p).map(isDesk) ?? false }
}

// MARK: IPC (not gated: the user's own CLI and menu; no session needed)

/// The desks and the apps in them.
public struct TCUDeskListRequest: TCURequest {
    public typealias Response = TCUDeskStatus
    public init() {}
}

/// Brings a desk app's windows to the user's display (`here`) or puts them back on its desk (`back`). `app` is a pid,
/// bundle id or app name among the desk apps.
public struct TCUDeskMoveAppRequest: TCURequest {
    public typealias Response = TCUDeskStatus
    public enum Destination: String, Codable, Sendable { case here, back }
    public var app: String
    public var to: Destination
    public init(app: String, to: Destination) { self.app = app; self.to = to }
}

public struct TCUDeskStatus: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var desks: [TCUDeskInfo]
    public init(enabled: Bool, desks: [TCUDeskInfo]) { self.enabled = enabled; self.desks = desks }
}

public struct TCUDeskInfo: Codable, Sendable, Equatable {
    public var slot: Int
    /// The conversation (thread id) the desk belongs to; nil while it is empty and waiting to be released or reused.
    public var conversation: String?
    public var displayID: UInt32
    /// Global top-left points.
    public var bounds: CGRect
    public var apps: [TCUDeskApp]
    /// Backing pixels per point (2: a Retina desk); nil from an older driver.
    public var scale: Double?
    public init(slot: Int, conversation: String?, displayID: UInt32, bounds: CGRect, apps: [TCUDeskApp], scale: Double? = nil) {
        self.slot = slot; self.conversation = conversation; self.displayID = displayID; self.bounds = bounds; self.apps = apps
        self.scale = scale
    }
}

public struct TCUDeskApp: Codable, Sendable, Equatable {
    public var pid: Int32
    public var bundleIdentifier: String
    public var name: String
    /// Brought to the user's display; `back` returns it.
    public var here: Bool
    public init(pid: Int32, bundleIdentifier: String, name: String, here: Bool) {
        self.pid = pid; self.bundleIdentifier = bundleIdentifier; self.name = name; self.here = here
    }
}

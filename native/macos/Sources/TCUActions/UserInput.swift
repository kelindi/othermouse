import AppKit
import CoreGraphics

/// The user's own input, forwarded into a background app with the agent's recipes (`Synth`): the desk viewer's
/// "click to control" (TCUViewer). Same `CGEventPostToPid` path, window fields 91/92 and `CGEventSetWindowLocation`, so
/// the pointer never moves and the user's frontmost app keeps the keyboard.
public enum UserInput {
    /// The window an event goes to: its owner, id and frame (global points, top-left origin).
    public struct Window: Sendable, Equatable {
        public var pid: pid_t
        public var windowID: CGWindowID
        public var frame: CGRect
        public init(pid: pid_t, windowID: CGWindowID, frame: CGRect) { self.pid = pid; self.windowID = windowID; self.frame = frame }
        var target: EventTarget { EventTarget(pid: pid, windowID: windowID, frame: frame) }
    }

    /// A mouse event at global point `p` (`clickCount` and `eventNumber` from the user's NSEvent, so double clicks and
    /// drags pair up).
    public static func mouse(_ type: NSEvent.EventType, at p: CGPoint, window: Window, button: Int, clickCount: Int,
                             flags: CGEventFlags, eventNumber: Int) {
        guard let e = Synth.mouseEvent(type, at: p, target: window.target, button: button, clickCount: clickCount,
                                       flags: flags, eventNumber: eventNumber) else { return }
        Synth.post(e, to: window.pid)
    }

    /// The user's scroll event (phases, momentum and precise deltas kept), re-addressed to `window` at `p`.
    public static func scroll(_ event: CGEvent, at p: CGPoint, window: Window) {
        guard let e = event.copy() else { return }
        e.location = p
        e.setIntegerValueField(CGEventField(rawValue: 91)!, value: Int64(window.windowID))
        e.setIntegerValueField(CGEventField(rawValue: 92)!, value: Int64(window.windowID))
        e.setIntegerValueField(Synth.windowNumberField, value: Int64(window.windowID))
        SPI.setWindowLocation?(e, Synth.windowLocal(p, frame: window.frame))
        Synth.post(e, to: window.pid)
    }

    /// A key or modifier event as the user typed it.
    public static func key(_ event: CGEvent, pid: pid_t) {
        guard let e = event.copy() else { return }
        Synth.post(e, to: pid)
    }

    /// For as long as the user controls `window`'s app: it believes it is active with that window key (the agent's
    /// FocusSession), so text fields take the forwarded keys. `end()` hands focus back.
    public final class Focus: @unchecked Sendable {
        private let session: FocusSession
        fileprivate init(_ session: FocusSession) { self.session = session }
        public func end() { session.finish() }
    }

    public static func focus(_ window: Window) async -> Focus {
        Focus(await FocusSession.begin(pid: window.pid, window: window.target))
    }
}

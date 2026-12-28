import AppKit
import ApplicationServices
import CoreGraphics
import TCUProtocol
import TCUPerception

/// The process and window synthetic events are addressed to. `frame` is in global points, top-left origin.
struct EventTarget: Sendable {
    var pid: pid_t
    var windowID: CGWindowID
    var frame: CGRect
}

/// Background input recipes. Everything goes out with `CGEventPostToPid`, so the
/// hardware cursor never moves and the user's frontmost app keeps keyboard focus.
enum Synth {
    // MARK: Pure geometry (unit-tested)

    /// Screenshot pixel → global screen point.
    static func screenPoint(pixel: CGPoint, frame: CGRect, scale: CGFloat) -> CGPoint {
        let s = scale > 0 ? scale : 1
        return CGPoint(x: frame.minX + pixel.x / s, y: frame.minY + pixel.y / s)
    }

    /// Global point → the window-local point `CGEventSetWindowLocation` expects: top-left origin for normal
    /// windows (verified); `flipped` mirrors Y by the window height.
    static func windowLocal(_ p: CGPoint, frame: CGRect, flipped: Bool = false) -> CGPoint {
        let y = p.y - frame.minY
        return CGPoint(x: p.x - frame.minX, y: flipped ? frame.height - y : y)
    }

    /// Scroll deltas in pixels: `round(pages × max(size, 100))`; up +dy, down −dy, left −dx, right +dx.
    static func scrollDelta(direction: String, pages: Double, size: CGSize) -> (dx: Int32, dy: Int32) {
        let vertical = direction == "up" || direction == "down"
        let px = Int32((pages * Double(max(vertical ? size.height : size.width, 100))).rounded())
        switch direction {
        case "up": return (0, px)
        case "down": return (0, -px)
        case "left": return (-px, 0)
        default: return (px, 0)
        }
    }

    // MARK: Posting

    private static let counter = EventCounter()

    private static func now() -> CGEventTimestamp { CGEventTimestamp(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }

    static func post(_ e: CGEvent, to pid: pid_t) {
        e.timestamp = now()
        e.postToPid(pid)
    }

    // MARK: Mouse

    static func mouseTypes(button: Int) -> (down: NSEvent.EventType, up: NSEvent.EventType, dragged: NSEvent.EventType) {
        switch button {
        case 1: return (.rightMouseDown, .rightMouseUp, .rightMouseDragged)
        case 2: return (.otherMouseDown, .otherMouseUp, .otherMouseDragged)
        default: return (.leftMouseDown, .leftMouseUp, .leftMouseDragged)
        }
    }

    static func mouseEvent(_ type: NSEvent.EventType, at p: CGPoint, target: EventTarget, button: Int = 0,
                           clickCount: Int = 1, flags: CGEventFlags = [], eventNumber: Int) -> CGEvent? {
        let local = windowLocal(p, frame: target.frame)
        guard let e = NSEvent.mouseEvent(with: type, location: local,
                                         modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flags.rawValue)),
                                         timestamp: 0, windowNumber: Int(target.windowID), context: nil,
                                         eventNumber: eventNumber, clickCount: clickCount, pressure: 1.0)?.cgEvent
        else { return nil }
        e.flags = flags
        e.location = p
        e.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        e.setIntegerValueField(.mouseEventSubtype, value: 3)
        e.setIntegerValueField(CGEventField(rawValue: 91)!, value: Int64(target.windowID))
        e.setIntegerValueField(CGEventField(rawValue: 92)!, value: Int64(target.windowID))
        SPI.setWindowLocation?(e, local)
        return e
    }

    /// Build both halves before posting. Never switch dispatch routes after sending input.
    static func pressLiveButton(_ button: LiveButton) throws {
        let target = EventTarget(pid: button.pid, windowID: button.windowID, frame: button.bounds)
        let number = counter.next()
        guard let down = mouseEvent(.leftMouseDown, at: button.point, target: target, eventNumber: number),
              let up = mouseEvent(.leftMouseUp, at: button.point, target: target, eventNumber: number) else {
            throw ServiceError(.accessibilityError, "Unable to construct button press.")
        }
        down.setIntegerValueField(.eventSourceUserData, value: button.tag)
        up.setIntegerValueField(.eventSourceUserData, value: button.tag)
        var timing = LiveTiming()
        post(down, to: button.pid)
        post(up, to: button.pid)
        timing.record("buttonPost")
    }

    /// `clickCount` down/up pairs, each pair sharing one event number, held `hold` seconds.
    static func click(at p: CGPoint, target: EventTarget, button: Int, clickCount: Int, hold: Double,
                      flags: CGEventFlags = []) async {
        let t = mouseTypes(button: button)
        for i in 1...max(clickCount, 1) {
            let n = counter.next()
            if let down = mouseEvent(t.down, at: p, target: target, button: button, clickCount: i, flags: flags, eventNumber: n) {
                post(down, to: target.pid)
            }
            await sleep(hold)
            if let up = mouseEvent(t.up, at: p, target: target, button: button, clickCount: i, flags: flags, eventNumber: n) {
                post(up, to: target.pid)
            }
            if i < clickCount { await sleep(0.03) }
        }
    }

    /// Down at `from`, ≥ 10 dragged events ~8 ms apart along the line, up at `to`.
    static func drag(from a: CGPoint, to b: CGPoint, target: EventTarget) async {
        let n = counter.next()
        let steps = max(10, Int(hypot(b.x - a.x, b.y - a.y) / 20))
        if let e = mouseEvent(.leftMouseDown, at: a, target: target, eventNumber: n) { post(e, to: target.pid) }
        await sleep(0.05)
        for i in 1...steps {
            let f = CGFloat(i) / CGFloat(steps)
            let p = CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
            if let e = mouseEvent(.leftMouseDragged, at: p, target: target, eventNumber: n) { post(e, to: target.pid) }
            await sleep(0.008)
        }
        await sleep(0.05)
        if let e = mouseEvent(.leftMouseUp, at: b, target: target, eventNumber: n) { post(e, to: target.pid) }
    }

    /// One pixel-unit wheel event. wheelCount 2 so the horizontal axis is honoured, and the window-number
    /// field 51 so AppKit routes it to the window even while the app is inactive.
    static func scroll(at p: CGPoint, dx: Int32, dy: Int32, target: EventTarget) {
        guard let e = CGEvent(scrollWheelEvent2Source: CGEventSource(stateID: .hidSystemState), units: .pixel,
                              wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
        e.location = p
        e.setIntegerValueField(CGEventField(rawValue: 91)!, value: Int64(target.windowID))
        e.setIntegerValueField(CGEventField(rawValue: 92)!, value: Int64(target.windowID))
        e.setIntegerValueField(windowNumberField, value: Int64(target.windowID))
        SPI.setWindowLocation?(e, windowLocal(p, frame: target.frame))
        post(e, to: target.pid)
    }

    /// Undocumented CGEventField carrying the NSEvent window number (`NSEvent.cgEvent` fills it for mouse events).
    static let windowNumberField = CGEventField(rawValue: 51)!

    // MARK: Keyboard

    private static var keySource: CGEventSource? { CGEventSource(stateID: .combinedSessionState) }

    private static func flagsChanged(_ flags: CGEventFlags, keyCode: CGKeyCode = 0, pid: pid_t) {
        guard let e = CGEvent(source: keySource) else { return }
        e.type = .flagsChanged
        e.flags = flags
        if keyCode != 0 { e.setIntegerValueField(.keyboardEventKeycode, value: Int64(keyCode)) }
        post(e, to: pid)
    }

    private static func key(_ k: KeyPress, down: Bool, flags: CGEventFlags, pid: pid_t) {
        guard let e = CGEvent(keyboardEventSource: keySource, virtualKey: k.keyCode, keyDown: down) else { return }
        e.flags = flags
        if let s = k.string {
            let u = Array(s.utf16)
            e.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
        }
        post(e, to: pid)
    }

    /// Types characters: per character flagsChanged(mods) → down → up → flagsChanged(original).
    static func type(_ presses: [KeyPress], pid: pid_t) async {
        let base = CGEventSource.flagsState(.combinedSessionState)
        for k in presses {
            let f = base.union(k.flags)
            flagsChanged(f, pid: pid)
            key(k, down: true, flags: f, pid: pid)
            key(k, down: false, flags: f, pid: pid)
            flagsChanged(base, pid: pid)
            await sleep(0.002)
        }
    }

    /// A chord: key-downs in order (modifiers as flagsChanged), hold, key-ups in reverse.
    static func chord(_ keys: [KeyPress], hold: Double, pid: pid_t) async {
        let flags = chordDown(keys, pid: pid)
        await sleep(hold)
        chordUp(keys, flags: flags, pid: pid)
    }

    /// Presses the chord's keys and returns the flags now held (base session flags + chord modifiers).
    static func chordDown(_ keys: [KeyPress], pid: pid_t) -> CGEventFlags {
        var flags = CGEventSource.flagsState(.combinedSessionState)
        for k in keys {
            flags.formUnion(k.flags)
            if k.isModifier { flagsChanged(flags, keyCode: k.keyCode, pid: pid) } else { key(k, down: true, flags: flags, pid: pid) }
        }
        return flags
    }

    static func chordUp(_ keys: [KeyPress], flags held: CGEventFlags, pid: pid_t) {
        let base = CGEventSource.flagsState(.combinedSessionState)
        var flags = held
        for k in keys.reversed() {
            if k.isModifier {
                flags.subtract(k.flags)
                flagsChanged(flags.union(base), keyCode: k.keyCode, pid: pid)
            } else {
                key(k, down: false, flags: flags, pid: pid)
            }
        }
        flagsChanged(base, pid: pid)
    }

    // MARK: Synthetic activation

    static func notifyActivated(pid: pid_t, windowID: CGWindowID) {
        let e = NSEvent.otherEvent(with: .appKitDefined, location: .zero,
                                   modifierFlags: NSEvent.ModifierFlags(rawValue: windowID != 0 ? 0xC0000 : 0),
                                   timestamp: 0, windowNumber: Int(windowID), context: nil, subtype: 1, data1: 0, data2: 0)
        if let cg = e?.cgEvent { post(cg, to: pid) }
    }

    static func notifyDeactivated(pid: pid_t) {
        if let cg = NSEvent.otherEvent(with: .appKitDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                       windowNumber: 0, context: nil, subtype: 2, data1: 0, data2: 0)?.cgEvent {
            post(cg, to: pid)
        }
        if let t = NSEvent.EventType(rawValue: 21),
           let cg = NSEvent.otherEvent(with: t, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                       context: nil, subtype: Int16(bitPattern: 0x8000) /* kCPSNotifyKeyFocusReturned */, data1: 0, data2: 0)?.cgEvent {
            post(cg, to: pid)
        }
    }

    static func sleep(_ seconds: Double) async {
        guard seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    }

    /// `CGSessionCopyCurrentDictionary()["kCGSSessionSecureInputPID"]`, 0 when nobody holds secure input.
    static func secureInputPID() -> pid_t {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return 0 }
        return (d["kCGSSessionSecureInputPID"] as? NSNumber)?.int32Value ?? 0
    }
}

private final class EventCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { n += 1; return n } }
}

/// Keeps a background app believing it is active and key for the length of one action:
/// a per-pid tap drops the window server's "deactivated" (AppKitDefined subtype 2) and "lost key focus"
/// (type 21, 0x1000) events; `finish()` removes the tap and posts deactivate + key-focus-returned.
/// It also undoes focus steals the action caused (re-fronts the user's previous app); while it runs, the
/// session-wide focus guard leaves `pid` to it (an `.action` expected activation).
final class FocusSession {
    let pid: pid_t
    private let previousFront: NSRunningApplication?
    private let active: Bool
    private var expected: ExpectedActivations.Token?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    private init(pid: pid_t) {
        self.pid = pid
        previousFront = NSWorkspace.shared.frontmostApplication
        active = previousFront?.processIdentifier != pid
    }

    /// Makes app `pid` believe it is active with `window` key. No-op when it really is frontmost.
    /// Waits until AX reports `AXFrontmost` (the app's own `NSApp.isActive`). A window only becomes key from a
    /// mouse-down, so when it is not key we click its title bar first.
    static func begin(pid: pid_t, window: EventTarget) async -> FocusSession {
        let s = FocusSession(pid: pid)
        guard s.active else { return s }
        s.expected = ExpectedActivations.shared.begin(pid: pid, .action)
        s.installTap()
        Synth.notifyActivated(pid: pid, windowID: window.windowID)
        let app = AXUIElementCreateApplication(pid)
        for _ in 0..<25 where (AX.attr(app, kAXFrontmostAttribute) as Bool?) != true { await Synth.sleep(0.01) }
        if window.windowID != 0, window.frame.width > 0, !Actions.isKeyWindow(window.windowID, pid: pid) {
            var t = window
            t.pid = pid
            await Synth.click(at: CGPoint(x: window.frame.midX, y: window.frame.minY + 6), target: t, button: 0,
                              clickCount: 1, hold: 0.02)
            for _ in 0..<25 where !Actions.isKeyWindow(window.windowID, pid: pid) { await Synth.sleep(0.01) }
        }
        return s
    }

    func finish() {
        if let source { CFRunLoopRemoveSource(TapThread.runLoop, source, .commonModes) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }  // invalidated: a disabled tap stays registered
        tap = nil; source = nil
        let handedOff = expected.map(ExpectedActivations.shared.handedOff) ?? false
        if let expected { ExpectedActivations.shared.end(expected) }
        expected = nil
        guard active else { return }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if handedOff && front == pid { return }
        Synth.notifyDeactivated(pid: pid)
        if let prev = previousFront, front == pid {
            SPI.setFront(pid: prev.processIdentifier, options: 0x200 /* causedByUser */)
        }
    }

    private func installTap() {
        let mask = (CGEventMask(1) << 13) | (CGEventMask(1) << 21)
        // A timed-out tap stays disabled; it lives for one action only.
        let callback: CGEventTapCallBack = { _, type, event, _ in
            if event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()),
               let ns = NSEvent(cgEvent: event),
               (type.rawValue == 13 && ns.subtype.rawValue == 2) || (type.rawValue == 21 && ns.subtype.rawValue == 0x1000) {
                return nil
            }
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreateForPid(pid: pid, place: .headInsertEventTap, options: .defaultTap,
                                              eventsOfInterest: mask, callback: callback, userInfo: nil) else { return }
        tap = t
        let src = CFMachPortCreateRunLoopSource(nil, t, 0)
        source = src
        CFRunLoopAddSource(TapThread.runLoop, src, .commonModes)
        CFRunLoopWakeUp(TapThread.runLoop)
    }
}

/// One background thread whose run loop services our per-pid taps (works with or without NSApp running).
enum TapThread {
    nonisolated(unsafe) static let runLoop: CFRunLoop = {
        let ready = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var loop: CFRunLoop!
        let thread = Thread {
            loop = CFRunLoopGetCurrent()
            // Keep the loop alive with no sources.
            var ctx = CFRunLoopSourceContext()
            CFRunLoopAddSource(loop, CFRunLoopSourceCreate(nil, 0, &ctx), .commonModes)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "tcu.actions.taps"
        thread.start()
        ready.wait()
        return loop
    }()
}

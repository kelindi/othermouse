import AppKit
import ApplicationServices
import TCUProtocol

/// The parts of the focused editable text element that typing must change. nil = could not be read.
struct TextProbe: Equatable {
    var count: Int?
    var selection: NSRange?
    /// Only read when `count` is unavailable (avoids copying a huge document twice per action).
    var value: String?

    /// Reads an editable element (settable `AXValue`); nil when it is not one or nothing is readable.
    static func read(_ e: AXUIElement) -> TextProbe? {
        guard AX.isSettable(e, kAXValueAttribute) else { return nil }
        var p = TextProbe(count: AX.attr(e, kAXNumberOfCharactersAttribute))
        var r = CFRange()
        if let v: AXValue = AX.attr(e, kAXSelectedTextRangeAttribute), AXValueGetValue(v, .cfRange, &r) {
            p.selection = NSRange(location: r.location, length: r.length)
        }
        if p.count == nil { p.value = AX.attr(e, kAXValueAttribute) }
        return p == TextProbe() ? nil : p
    }

    /// Polls until the element no longer reads `before` or `timeout` passes; returns the last reading.
    static func settle(_ e: AXUIElement, from before: TextProbe, timeout: Double = 1) async -> TextProbe? {
        let end = Date() + timeout
        var now = read(e)
        while now == before, Date() < end {
            await Synth.sleep(0.03)
            now = read(e)
        }
        return now
    }
}

/// When an app ignores background input, really activate it, redo the
/// input once, and give the front back to the user's app. Disabled with `TCU_ACTIVATION_FALLBACK=0`.
enum ActivationFallback {
    static var enabled: Bool { ProcessInfo.processInfo.environment["TCU_ACTIVATION_FALLBACK"] != "0" }

    /// Typing was ignored only when the focused editable element is still focused and reads exactly the same
    /// after the keys settled. Everything ambiguous answers false so input is never applied twice: unreadable
    /// element, focus moved, empty text, or control characters (Return/Tab may submit or move focus without
    /// changing the text).
    static func typingIgnored(text: String, before: TextProbe?, after: TextProbe?, stillFocused: Bool) -> Bool {
        guard stillFocused, let before, let after, !text.isEmpty,
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return false }
        return before == after
    }

    /// Brings `pid` (and `window`) to the front for real, runs `body`, then re-fronts the app that was frontmost.
    /// `body` does not run when the activation cannot be confirmed through AX.
    static func inForeground(pid: pid_t, window: EventTarget, _ body: () async -> Void) async {
        let previous = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let expected = ExpectedActivations.shared.begin(pid: pid, .intended)  // not undone by the focus guard
        defer { ExpectedActivations.shared.end(expected) }  // runs after the re-front below
        defer {
            if let previous, previous != pid, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
               !ExpectedActivations.shared.handedOff(expected) {
                SPI.setFront(pid: previous, options: 0x200 /* causedByUser */)
            }
        }
        guard SPI.setFront(pid: pid, windowID: window.windowID, options: 0x200) else { return }
        let app = AXUIElementCreateApplication(pid)
        func ready() -> Bool {
            (AX.attr(app, kAXFrontmostAttribute) as Bool?) == true
                && (window.windowID == 0 || Actions.isKeyWindow(window.windowID, pid: pid))
        }
        for _ in 0..<50 where !ready() { await Synth.sleep(0.01) }
        guard ready() else { return }
        await body()
    }
}

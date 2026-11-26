import AppKit
import ApplicationServices
import TCUPerception
import TCUProtocol

/// Small AX helpers.
enum AX {
    static func attr<T>(_ e: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success else { return nil }
        return v as? T
    }

    static func element(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func frame(_ e: AXUIElement) -> CGRect? {
        var p = CGPoint.zero, s = CGSize.zero
        guard let pv: AXValue = attr(e, kAXPositionAttribute), let sv: AXValue = attr(e, kAXSizeAttribute),
              AXValueGetValue(pv, .cgPoint, &p), AXValueGetValue(sv, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }

    static func actions(_ e: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(e, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    static func actionDescription(_ e: AXUIElement, _ action: String) -> String? {
        var d: CFString?
        guard AXUIElementCopyActionDescription(e, action as CFString, &d) == .success else { return nil }
        return d as String?
    }

    static func isSettable(_ e: AXUIElement, _ name: String) -> Bool {
        var b = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(e, name as CFString, &b) == .success && b.boolValue
    }

    /// `AXScrollToVisible` → `Scroll To Visible`: the fallback human name when an app has no description.
    static func humanName(_ action: String) -> String {
        let bare = action.hasPrefix("AX") ? String(action.dropFirst(2)) : action
        return bare.replacing(/([a-z])([A-Z])/) { "\($0.1) \($0.2)" }
    }

    static func window(of app: pid_t) -> AXUIElement? {
        let a = AXUIElementCreateApplication(app)
        return element(a, kAXFocusedWindowAttribute) ?? element(a, kAXMainWindowAttribute)
            ?? (attr(a, kAXWindowsAttribute) as [AXUIElement]?)?.first
    }
}

/// Text search for `selectText` (UTF-16 offsets, as AX ranges use). The first occurrence whose surrounding text
/// matches `prefix`/`suffix` wins.
func findText(_ text: String, in value: String, prefix: String?, suffix: String?) -> NSRange? {
    let v = value as NSString
    var from = 0
    while from <= v.length {
        let r = v.range(of: text, range: NSRange(location: from, length: v.length - from))
        guard r.location != NSNotFound, !text.isEmpty else { return nil }
        let before = v.substring(to: r.location), after = v.substring(from: NSMaxRange(r))
        if before.hasSuffix(prefix ?? ""), after.hasPrefix(suffix ?? "") { return r }
        from = r.location + 1
    }
    return nil
}

/// PerformAction.
enum Actions {
    /// Element lookup; the store in production, replaceable by live tests that find elements themselves.
    nonisolated(unsafe) static var resolveElement: @Sendable (Int, ResolvedApp) async throws -> UncheckedElement = {
        try await AXSnapshotStore.shared.uncheckedElement($0, in: $1)
    }

    static let alwaysSimulateClick = ProcessInfo.processInfo.environment["TCU_ALWAYS_SIMULATE_CLICK"] == "1"

    static func perform(_ action: ComputerUseIPCAction, app: ResolvedApp) async throws {
        let store = AXSnapshotStore.shared
        switch action {
        case let .click(at, button, count, duration, key):
            switch at {
            case let .coordinate(px):
                let target = try await coordinateTarget(app)
                let p = Synth.screenPoint(pixel: px, frame: target.frame, scale: target.scale)
                try await simulatedClick(at: p, app: app, window: target.event, button: button, count: count,
                                         duration: duration, key: key)
            case let .elementID(id):
                let el = try await element(id, app, store)
                let window = elementTarget(el, app: app)
                let canPress = button == 0 && count == 1 && key == nil && duration == nil && !alwaysSimulateClick
                    && AX.actions(el).contains(kAXPressAction)
                if canPress {
                    let center = AX.frame(el).map { CGPoint(x: $0.midX, y: $0.midY) }
                    await act(app, "click", window, center) {
                        _ = AXUIElementPerformAction(el, kAXPressAction as CFString)
                    }
                } else {
                    let p = clickablePoint(el, window: window)
                    try await simulatedClick(at: p, app: app, window: window, button: button, count: count,
                                             duration: duration, key: key, element: el)
                }
            }

        case let .performSecondaryAction(id, name):
            let el = try await element(id, app, store)
            let raw = AX.actions(el).filter { $0 != kAXPressAction }
                .first { AX.actionDescription(el, $0) == name || AX.humanName($0) == name || $0 == name }
            guard let raw else { throw ServiceError(.invalidRequest, "\(name) is not a valid secondary action for \(id)") }
            await act(app, "performSecondaryAction", elementTarget(el, app: app), nil) {
                _ = AXUIElementPerformAction(el, raw as CFString)
            }

        case let .setValue(id, value):
            let el = try await element(id, app, store)
            guard AX.isSettable(el, kAXValueAttribute) else {
                throw ServiceError(.invalidRequest, "Cannot set a value for an element that is not settable")
            }
            let window = elementTarget(el, app: app)
            try await act(app, "setValue", window, nil) {
                let err = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, value as CFString)
                guard err == .success else {
                    throw ServiceError(.accessibilityError, "Accessibility error \(err.rawValue) while setting a value.")
                }
                if (AX.attr(el, kAXSubroleAttribute) as String?) == "AXSearchField" {
                    let focus = await FocusSession.begin(pid: app.pid, window: window)
                    defer { focus.finish() }
                    AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                    await Synth.type([KeyPress(keyCode: 36, flags: [], string: "\r")], pid: app.pid)
                }
            }

        case let .selectText(id, text, prefix, suffix, selection):
            let el = try await element(id, app, store)
            let value = (AX.attr(el, kAXValueAttribute) as String?) ?? ""
            guard var r = findText(text, in: value, prefix: prefix, suffix: suffix) else {
                throw ServiceError(.invalidRequest, "Could not find the text \"\(text)\" in element \(id)")
            }
            if selection == .cursorBefore { r.length = 0 }
            if selection == .cursorAfter { r = NSRange(location: NSMaxRange(r), length: 0) }
            var cf = CFRange(location: r.location, length: r.length)
            try await act(app, "selectText", elementTarget(el, app: app), nil) {
                let err = AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString,
                                                       AXValueCreate(.cfRange, &cf)!)
                guard err == .success else {
                    throw ServiceError(.accessibilityError, "Accessibility error \(err.rawValue) while selecting text.")
                }
            }

        case let .scroll(at, direction, pages):
            guard pages > 0 else { throw ServiceError(.invalidRequest, "pages must be greater than 0") }
            let window: EventTarget, point: CGPoint, size: CGSize
            switch at {
            case let .coordinate(px):
                let t = try await coordinateTarget(app)
                window = t.event
                point = Synth.screenPoint(pixel: px, frame: t.frame, scale: t.scale)
                let hit = elementAt(point, pid: app.pid)
                size = (hit.flatMap(scrollArea).flatMap(AX.frame) ?? t.frame).size
            case let .elementID(id):
                let el = try await element(id, app, store)
                window = elementTarget(el, app: app)
                // Always the wheel event. AXScroll…ByPage on a background AppKit scroll area jumps back
                // toward the caret instead of paging; re-add an AX path only with a verified target.
                let f = (scrollArea(el).flatMap(AX.frame) ?? AX.frame(el)) ?? window.frame
                let visible = f.intersection(window.frame).isNull ? f : f.intersection(window.frame)
                point = CGPoint(x: visible.midX, y: visible.midY)
                size = f.size
            }
            let d = Synth.scrollDelta(direction: direction.rawValue, pages: pages, size: size)
            await act(app, "scroll", window, point) {
                Synth.scroll(at: point, dx: d.dx, dy: d.dy, target: window)
            }

        case let .drag(fromPx, toPx):
            let t = try await coordinateTarget(app)
            let a = Synth.screenPoint(pixel: fromPx, frame: t.frame, scale: t.scale)
            let b = Synth.screenPoint(pixel: toPx, frame: t.frame, scale: t.scale)
            var target = t.event
            target.pid = elementAt(a, pid: app.pid).flatMap(SPI.actualPid) ?? app.pid
            await act(app, "drag", target, a, end: b) {
                let focus = await FocusSession.begin(pid: app.pid, window: target)
                defer { focus.finish() }
                await Synth.drag(from: a, to: b, target: target)
            }

        case let .pressKey(chord, duration):
            let map = await MainActor.run { Keys.currentLayoutMap() }
            let keys = try Keys.parse(chord, charMap: map)
            let window = try await anyTarget(app)
            await act(app, "pressKey", window, nil) {
                let focus = await FocusSession.begin(pid: app.pid, window: window)
                defer { focus.finish() }
                if duration == nil, Menus.pressShortcut(pid: app.pid, keys: keys) { return }
                await Synth.chord(keys, hold: duration ?? 0, pid: app.pid)
            }

        case let .type(text):
            let holder = Synth.secureInputPID()
            if holder != 0 && holder != app.pid {
                throw ServiceError(.invalidRequest, "Secure input is active in another app; typing would be dropped.")
            }
            let map = await MainActor.run { Keys.currentLayoutMap() }
            let presses = text.map { ch in
                Keys.press(for: ch, charMap: map) ?? KeyPress(keyCode: 0, flags: [], string: String(ch))
            }
            let window = try await anyTarget(app)
            await act(app, "type", window, nil) {
                let focus = await FocusSession.begin(pid: app.pid, window: window)
                let field = focusedElement(app.pid)
                if let field { AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue) }
                let before = ActivationFallback.enabled ? field.flatMap(TextProbe.read) : nil
                await Synth.type(presses, pid: app.pid)
                // Verify by AX that the app took the keys; only an unambiguous "nothing changed"
                // triggers one retry with real activation.
                var after: TextProbe?, stillFocused = false
                if let field, let before {
                    after = await TextProbe.settle(field, from: before)
                    stillFocused = focusedElement(app.pid).map { CFEqual($0, field) } ?? false
                }
                focus.finish()
                guard let field, let before, ActivationFallback.typingIgnored(text: text, before: before, after: after,
                                                                              stillFocused: stillFocused) else { return }
                FileHandle.standardError.write(Data("tcu actions: \(app.bundleIdentifier) ignored background typing; retrying with real activation\n".utf8))
                await ActivationFallback.inForeground(pid: app.pid, window: window) {
                    AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                    await Synth.type(presses, pid: app.pid)
                    _ = await TextProbe.settle(field, from: before)
                }
            }

        case let .paste(text, format):
            let map = await MainActor.run { Keys.currentLayoutMap() }
            let cmdV = try Keys.parse("super+v", charMap: map)
            let window = try await anyTarget(app)
            await act(app, "paste", window, nil) {
                await paste(text: text, format: format.rawValue, cmdV: cmdV, window: window)
            }
        }
        await store.noteActionPerformed(in: app)
    }

    // MARK: Helpers

    /// Save the pasteboard, write ours, ⌘V, restore after 500 ms (only if nobody wrote to it meanwhile).
    @MainActor
    private static func paste(text: String, format: String, cmdV: [KeyPress], window: EventTarget) async {
        let pb = NSPasteboard.general
        let saved = Paste.snapshot(pb)
        pb.clearContents()
        pb.writeObjects(Paste.items(text: text, format: format))
        let ours = pb.changeCount
        let focus = await FocusSession.begin(pid: window.pid, window: window)
        if !Menus.pressShortcut(pid: window.pid, keys: cmdV) { await Synth.chord(cmdV, hold: 0, pid: window.pid) }
        await Synth.sleep(0.5)
        focus.finish()
        if pb.changeCount == ours {
            pb.clearContents()
            if !saved.isEmpty { pb.writeObjects(saved) }
        }
    }

    /// willAct → body → didAct; the overlay finishes its move before `willAct` returns.
    private static func act(_ app: ResolvedApp, _ kind: String, _ window: EventTarget, _ point: CGPoint?,
                            end: CGPoint? = nil, clickCount: Int = 1, _ body: () async throws -> Void) async rethrows {
        var ref = app.ref
        ref.windowID = window.windowID == 0 ? nil : window.windowID
        await AgentActivityHub.shared.post(.willAct(ref, kind: kind, screenPoint: point, clickCount: clickCount))
        try await body()
        await AgentActivityHub.shared.post(.didAct(ref, kind: kind, screenPoint: end ?? point))
    }

    private static func simulatedClick(at p: CGPoint, app: ResolvedApp, window: EventTarget, button: Int, count: Int,
                                       duration: Double?, key: String?, element: AXUIElement? = nil) async throws {
        var keys: [KeyPress] = []
        if let key {
            let map = await MainActor.run { Keys.currentLayoutMap() }
            keys = try Keys.parse(key, charMap: map)
        }
        var target = window
        target.pid = (element ?? elementAt(p, pid: app.pid)).flatMap(SPI.actualPid) ?? app.pid
        await act(app, "click", target, p, clickCount: max(count, 1)) {
            let focus = await FocusSession.begin(pid: app.pid, window: target)
            defer { focus.finish() }
            let flags = keys.isEmpty ? [] : Synth.chordDown(keys, pid: app.pid)
            await Synth.click(at: p, target: target, button: button, clickCount: count, hold: duration ?? 0.05,
                              flags: keys.isEmpty ? [] : flags)
            if !keys.isEmpty { Synth.chordUp(keys, flags: flags, pid: app.pid) }
        }
    }

    /// The window's own `AXFocused` (AppKit `isKeyWindow`); `AXFocusedWindow` stays set while inactive.
    static func isKeyWindow(_ wid: CGWindowID, pid: pid_t) -> Bool {
        let windows = (AX.attr(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as [AXUIElement]?) ?? []
        guard let w = windows.first(where: { SPI.windowID(of: $0) == wid }) else { return false }
        return (AX.attr(w, kAXFocusedAttribute) as Bool?) == true
    }

    private static func element(_ id: String, _ app: ResolvedApp, _ store: AXSnapshotStore) async throws -> AXUIElement {
        guard let n = Int(id), n >= 0 else { throw ServiceError(.invalidRequest, "\(id) is an invalid element ID") }
        return try await resolveElement(n, app).element
    }

    /// Center of the element's visible frame after `AXScrollToVisible`.
    static func clickablePoint(_ el: AXUIElement, window: EventTarget) -> CGPoint {
        if AX.actions(el).contains("AXScrollToVisible") { _ = AXUIElementPerformAction(el, "AXScrollToVisible" as CFString) }
        let f = AX.frame(el) ?? window.frame
        let v = f.intersection(window.frame)
        let r = v.isNull || v.isEmpty ? f : v
        return CGPoint(x: r.midX, y: r.midY)
    }

    /// The window an element lives in (itself for a window), falling back to the app's focused/main window.
    static func elementTarget(_ el: AXUIElement, app: ResolvedApp) -> EventTarget {
        let isWindow = (AX.attr(el, kAXRoleAttribute) as String?) == kAXWindowRole
        let w = isWindow ? el : AX.element(el, kAXWindowAttribute) ?? AX.window(of: app.pid)
        return EventTarget(pid: app.pid, windowID: w.flatMap(SPI.windowID) ?? 0, frame: w.flatMap(AX.frame) ?? .zero)
    }

    /// The window that screenshot coordinates refer to: the latest snapshot's, else the app's focused window.
    static func coordinateTarget(_ app: ResolvedApp) async throws -> (event: EventTarget, frame: CGRect, scale: CGFloat) {
        if let w = await AXSnapshotStore.shared.window(of: app) {
            return (EventTarget(pid: app.pid, windowID: w.windowID, frame: w.frame), w.frame, w.scale)
        }
        guard let w = AX.window(of: app.pid), let wid = SPI.windowID(of: w), let f = AX.frame(w) else {
            throw ServiceError(.invalidRequest, "\(app.displayName) has no window to act on")
        }
        return (EventTarget(pid: app.pid, windowID: wid, frame: f), f, 1)
    }

    private static func anyTarget(_ app: ResolvedApp) async throws -> EventTarget {
        if let w = AX.window(of: app.pid), let wid = SPI.windowID(of: w) {
            return EventTarget(pid: app.pid, windowID: wid, frame: AX.frame(w) ?? .zero)
        }
        return try await coordinateTarget(app).event
    }

    static func focusedElement(_ pid: pid_t) -> AXUIElement? {
        AX.element(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute)
    }

    static func elementAt(_ p: CGPoint, pid: pid_t) -> AXUIElement? {
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid), Float(p.x), Float(p.y), &el) == .success
        else { return nil }
        return el
    }

    /// The element itself or its nearest `AXScrollArea` ancestor.
    static func scrollArea(_ el: AXUIElement) -> AXUIElement? {
        var cur: AXUIElement? = el
        for _ in 0..<12 {
            guard let c = cur else { return nil }
            if (AX.attr(c, kAXRoleAttribute) as String?) == kAXScrollAreaRole { return c }
            cur = AX.element(c, kAXParentAttribute)
        }
        return nil
    }
}

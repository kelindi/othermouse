import AppKit
import ApplicationServices
import Carbon

/// The real-desktop event source for Computer History and Record & Replay. Runs only while someone is
/// subscribed. Sources: app activation (NSWorkspace), a 1 s poll of the frontmost window's title and URL
/// (AX), a listen-only session event tap (clicks and keys, our own synthetic events skipped), the selected
/// text after a mouse-up or shortcut, and a bounded text snapshot of the focused window (`ax`).
/// Needs Accessibility only (the tap is listen-only).
@MainActor
public final class LiveEventSource {
    public static let shared = LiveEventSource()

    private struct Subscriber { var tick: (Date) -> Void; var handle: (Observation) -> Void }
    private var subscribers: [UUID: Subscriber] = [:]
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var timer: Timer?
    private var activation: NSObjectProtocol?
    private var front: NSRunningApplication?
    private var window = EventRecord.Window()
    private var secureFocus: Bool?
    private var lastAXHash: Int?
    private var lastAXAt = Date.distantPast
    nonisolated(unsafe) fileprivate static var tapPort: CFMachPort?

    public static let axSnapshotInterval: TimeInterval = 30
    static let axMaxNodes = 600
    static let axMaxChars = 4000

    public func subscribe(tick: @escaping (Date) -> Void, _ handle: @escaping (Observation) -> Void) -> UUID {
        let id = UUID()
        subscribers[id] = Subscriber(tick: tick, handle: handle)
        if subscribers.count == 1 { start() }
        return id
    }

    public func unsubscribe(_ id: UUID) {
        subscribers[id] = nil
        if subscribers.isEmpty { stop() }
    }

    func bundleURL(_ bundleID: String) -> String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?.path
    }

    private func start() {
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { LiveEventSource.shared.activated(app) }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { LiveEventSource.shared.poll() }
        }
        installTap()
        activated(NSWorkspace.shared.frontmostApplication)
    }

    private func stop() {
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        timer?.invalidate(); timer = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tap = nil; tapSource = nil; Self.tapPort = nil
        front = nil; window = EventRecord.Window(); lastAXHash = nil
    }

    private func send(_ payload: Observation.Payload, secure: Bool = false, app: NSRunningApplication? = nil) {
        let target = app ?? front
        let o = Observation(time: Date(), app: Self.info(target), window: target == front ? window : nil,
                            secureInput: secure, payload: payload)
        for s in subscribers.values { s.handle(o) }
    }

    static func info(_ app: NSRunningApplication?) -> EventRecord.App? {
        guard let app else { return nil }
        return EventRecord.App(bundleID: app.bundleIdentifier, name: app.localizedName, pid: app.processIdentifier)
    }

    // MARK: app and window

    private func activated(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != getpid() else { return }
        front = app
        window = Self.focusedWindow(pid: app.processIdentifier)
        secureFocus = nil
        send(.appActivated)
        snapshot(force: true)
    }

    private func poll() {
        let now = Date()
        for s in subscribers.values { s.tick(now) }
        guard let front else { return }
        let w = Self.focusedWindow(pid: front.processIdentifier)
        if w != window {
            window = w
            secureFocus = nil
            send(.windowChanged)
            snapshot(force: true)
        } else if now.timeIntervalSince(lastAXAt) >= Self.axSnapshotInterval {
            snapshot(force: false)
        }
    }

    private func snapshot(force: Bool) {
        guard let front else { return }
        lastAXAt = Date()
        let (role, text) = Self.windowText(pid: front.processIdentifier)
        guard !text.isEmpty else { return }
        let hash = text.hashValue
        if !force && hash == lastAXHash { return }
        lastAXHash = hash
        send(.axSnapshot(focusedRole: role, text: text), secure: role == "AXSecureTextField")
    }

    // MARK: event tap

    private func installTap() {
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                           eventsOfInterest: mask, callback: liveTapCallback, userInfo: nil) else {
            send(.diagnostic("event tap unavailable (Accessibility not granted?)"))
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        tap = port; tapSource = source; Self.tapPort = port
    }

    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .keyDown:
            guard let front, front.processIdentifier != getpid() else { return }
            let secure = IsSecureEventInputEnabled() || isSecureFocus(pid: front.processIdentifier)
            guard let payload = Self.keyPayload(event) else { return }
            send(payload, secure: secure)
            if case .shortcut = payload { readSelection(after: 0.15) }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            secureFocus = nil
            let p = event.location
            guard let pid = Self.windowOwner(at: p), pid != getpid() else { return }
            let button = type == .leftMouseDown ? "left" : type == .rightMouseDown ? "right" : "other"
            let count = Int(event.getIntegerValueField(.mouseEventClickState))
            send(.mouseDown(button: button, clickCount: max(1, count), x: p.x, y: p.y), app: NSRunningApplication(processIdentifier: pid))
        case .leftMouseUp:
            readSelection(after: 0.15)
        default: break
        }
    }

    static func keyPayload(_ event: CGEvent) -> Observation.Payload? {
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        if flags.contains(.maskCommand) || flags.contains(.maskControl) {
            var parts: [String] = []
            if flags.contains(.maskControl) { parts.append("ctrl") }
            if flags.contains(.maskAlternate) { parts.append("alt") }
            if flags.contains(.maskShift) { parts.append("shift") }
            if flags.contains(.maskCommand) { parts.append("cmd") }
            parts.append(keyName(code) ?? baseCharacter(event) ?? "key\(code)")
            return .shortcut(parts.joined(separator: "+"))
        }
        switch code {
        case 51: return .backspace
        case 36, 76: return .text("\n")
        case 48: return .text("\t")
        default: break
        }
        if code == 53 { return .shortcut("Escape") }
        if code != 49, keyName(code) != nil { return nil } // bare navigation/function keys are noise
        var length = 0
        var chars = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &chars)
        guard length > 0 else { return nil }
        let s = String(utf16CodeUnits: chars, count: length)
        return s.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control }) ? .text(s) : nil
    }

    static func keyName(_ code: Int64) -> String? {
        [53: "Escape", 123: "Left", 124: "Right", 125: "Down", 126: "Up", 115: "Home", 119: "End",
         116: "Page_Up", 121: "Page_Down", 117: "Delete", 36: "Return", 48: "Tab", 49: "space", 51: "BackSpace",
         122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10"][code]
    }

    private static func baseCharacter(_ event: CGEvent) -> String? {
        guard let copy = event.copy() else { return nil }
        copy.flags = []
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        copy.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &chars)
        return length > 0 ? String(utf16CodeUnits: chars, count: length).lowercased() : nil
    }

    private func readSelection(after delay: TimeInterval) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard let front = self.front, !self.subscribers.isEmpty else { return }
            let app = AXUIElementCreateApplication(front.processIdentifier)
            guard let focused = Self.element(app, kAXFocusedUIElementAttribute) else { return }
            let secure = Self.string(focused, kAXSubroleAttribute) == "AXSecureTextField" || Self.string(focused, kAXRoleAttribute) == "AXSecureTextField"
            guard let text = Self.string(focused, kAXSelectedTextAttribute), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            self.send(.selection(text), secure: secure || IsSecureEventInputEnabled())
        }
    }

    private func isSecureFocus(pid: pid_t) -> Bool {
        if let secureFocus { return secureFocus }
        let app = AXUIElementCreateApplication(pid)
        let focused = Self.element(app, kAXFocusedUIElementAttribute)
        let secure = focused.map { Self.string($0, kAXSubroleAttribute) == "AXSecureTextField" || Self.string($0, kAXRoleAttribute) == "AXSecureTextField" } ?? false
        secureFocus = secure
        return secure
    }

    // MARK: AX helpers

    static func element(_ e: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func string(_ e: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &value) == .success else { return nil }
        if let s = value as? String { return s }
        if let u = value as? URL { return u.absoluteString }
        return nil
    }

    static func children(_ e: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return (value as? [AXUIElement]) ?? []
    }

    static func focusedWindow(pid: pid_t) -> EventRecord.Window {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let win = element(app, kAXFocusedWindowAttribute) else { return EventRecord.Window() }
        return EventRecord.Window(title: string(win, kAXTitleAttribute), url: documentURL(win))
    }

    /// The browser page URL: the window's `AXDocument`, else the first web area's `AXURL` (bounded BFS).
    static func documentURL(_ window: AXUIElement) -> String? {
        if let doc = string(window, kAXDocumentAttribute), doc.hasPrefix("http") { return doc }
        var queue = [window], seen = 0
        while !queue.isEmpty, seen < 200 {
            let e = queue.removeFirst(); seen += 1
            if string(e, kAXRoleAttribute) == "AXWebArea" { return string(e, kAXURLAttribute).flatMap { $0.hasPrefix("http") ? $0 : nil } }
            queue += children(e)
        }
        return nil
    }

    /// Visible text of the focused window (static text, headings, non-secure field values), bounded.
    static func windowText(pid: pid_t) -> (role: String?, text: String) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let role = element(app, kAXFocusedUIElementAttribute).flatMap { string($0, kAXSubroleAttribute) == "AXSecureTextField" ? "AXSecureTextField" : string($0, kAXRoleAttribute) }
        guard let win = element(app, kAXFocusedWindowAttribute) else { return (role, "") }
        var lines: [String] = [], chars = 0, visited = 0
        var stack = [win]
        while let e = stack.popLast(), visited < axMaxNodes, chars < axMaxChars {
            visited += 1
            let r = string(e, kAXRoleAttribute)
            if r == "AXSecureTextField" || string(e, kAXSubroleAttribute) == "AXSecureTextField" { continue }
            if r == "AXStaticText" || r == "AXHeading" || r == "AXTextField" || r == "AXTextArea" || r == "AXLink" {
                let text = (string(e, kAXValueAttribute) ?? string(e, kAXTitleAttribute) ?? string(e, kAXDescriptionAttribute) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty, lines.last != text { lines.append(text); chars += text.count + 1 }
                if r != "AXHeading" && r != "AXLink" { continue }
            }
            stack += children(e).reversed()
        }
        return (role, String(lines.joined(separator: "\n").prefix(axMaxChars)))
    }

    static func windowOwner(at point: CGPoint) -> pid_t? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0 || (info[kCGWindowOwnerPID as String] as? pid_t) == getpid(),
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary), rect.contains(point) else { continue }
            return pid
        }
        return nil
    }
}

private let liveTapCallback: CGEventTapCallBack = { _, type, event, _ in
    let pass = Unmanaged.passUnretained(event)
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let port = LiveEventSource.tapPort { CGEvent.tapEnable(tap: port, enable: true) }
        return pass
    }
    // Our own synthetic input (agent actions) is not the user's activity.
    guard event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else { return pass }
    nonisolated(unsafe) let e = event // the tap runs on the main run loop; the event does not outlive this call
    MainActor.assumeIsolated { LiveEventSource.shared.handle(type, e) }
    return pass
}

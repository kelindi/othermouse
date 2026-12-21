import AppKit
import ApplicationServices
import CoreGraphics
import TCUProtocol

/// Contract between TCUPerception (implements) and TCUActions (consumes).
public struct CapturedWindow: Sendable {
    public var windowID: CGWindowID
    /// Window frame in global screen points, top-left origin.
    public var frame: CGRect
    /// Screenshot pixels per screen point for the last screenshot of this window (usually the display scale).
    public var scale: CGFloat
    public init(windowID: CGWindowID, frame: CGRect, scale: CGFloat) {
        self.windowID = windowID; self.frame = frame; self.scale = scale
    }
}

/// AXUIElement is not Sendable; the store hands it out through this box (AX refs are safe to use from any thread).
public struct UncheckedElement: @unchecked Sendable {
    public let element: AXUIElement
    public init(element: AXUIElement) { self.element = element }
}

public actor AXSnapshotStore {
    public static let shared = AXSnapshotStore()

    /// Per-app observation state (keyed by pid).
    struct AppState {
        var lineage = AXLineage()
        var windowID: CGWindowID?
        var lastObserved: Date?
        var elements: [Int: AXRenderedElement] = [:]
        var records: [String: AXElementRecord] = [:]
        var window: CapturedWindow?
        var screenshotOwner: ResolvedApp?
        var lastAction: Date?
    }
    var apps: [pid_t: AppState] = [:]
    var settlers: [pid_t: SettleObserver] = [:]
    /// Apps whose AX we switched on (attribute name to revert at session end).
    var enabledAX: [pid_t: String] = [:]

    /// The live element for `elementID` in the latest rendered tree of `app`, re-fetching it when the
    /// cached AXUIElement went stale. Throws ServiceError(.invalidRequest, "<id> is an invalid element ID")
    /// when unknown, and refetch errors when 0 or several candidates match.
    public func element(_ elementID: Int, in app: ResolvedApp) async throws -> AXUIElement {
        guard let rendered = apps[app.pid]?.elements[elementID], let record = apps[app.pid]?.records[rendered.node.key] else {
            throw ServiceError(.invalidRequest, "\(elementID) is an invalid element ID")
        }
        if AX.isAlive(record.element) { return record.element }
        var capturer = AXCapturer(pid: app.pid)
        let fresh = capturer.capture().records.values
        var candidates = fresh.filter {
            $0.role == record.role && $0.subrole == record.subrole && $0.title == record.title && $0.identifier == record.identifier
        }
        if candidates.count > 1 { candidates = candidates.filter { $0.path == record.path } }
        switch candidates.count {
        case 1:
            apps[app.pid]?.records[rendered.node.key] = candidates[0]
            return candidates[0].element
        case 0: throw ServiceError(.invalidRequest, "Element \(elementID) no longer exists; call get_app_state again.")
        default: throw ServiceError(.invalidRequest, "Element \(elementID) is ambiguous after the UI changed; call get_app_state again.")
        }
    }

    /// `element(_:in:)` boxed for callers in other isolation domains (AXUIElement is not Sendable).
    public func uncheckedElement(_ elementID: Int, in app: ResolvedApp) async throws -> UncheckedElement {
        UncheckedElement(element: try await element(elementID, in: app))
    }

    /// Secondary action names exactly as rendered after "Secondary Actions:" for that element.
    public func secondaryActions(_ elementID: Int, in app: ResolvedApp) async throws -> [String] {
        guard let rendered = apps[app.pid]?.elements[elementID] else {
            throw ServiceError(.invalidRequest, "\(elementID) is an invalid element ID")
        }
        return AXRender.secondaryActions(rendered.node)
    }

    /// The window the latest snapshot of `app` was taken from (coordinate conversion, overlay, viewer).
    public func window(of app: ResolvedApp) async -> CapturedWindow? { apps[app.pid]?.window }

    /// Ink requires an actual screenshot from the same session, not an AX-only fallback scale.
    public func annotationWindow(of app: ResolvedApp) -> CapturedWindow? {
        guard let state = apps[app.pid], state.screenshotOwner == app,
              let observed = state.lastObserved, Date().timeIntervalSince(observed) < 60,
              state.lastAction.map({ $0 <= observed }) ?? true else { return nil }
        return state.window
    }

    /// Waits for the UI to settle after an action and invalidates cached state.
    public func noteActionPerformed(in app: ResolvedApp) async {
        let now = Date()
        apps[app.pid, default: AppState()].lastAction = now
        await settle(app.pid, after: now)
    }

    // MARK: Observation (GetSnapshot / AppStart)

    struct Observation: Sendable {
        var text: String
        var screenshot: URL?
        var windowID: CGWindowID?
    }

    /// Settle, capture the key window's AX tree and its screenshot, render (diff unless `full`).
    func observe(_ app: ResolvedApp, full: Bool, afterAction: ComputerUseIPCAppPerformActionRequest.Observation? = nil) async -> Observation {
        enableAccessibilityIfNeeded(app)
        // Actions.perform has already waited for quiet (including the busy indicator).
        if afterAction == nil { await settle(app.pid, after: apps[app.pid]?.lastAction) }
        if let w = AX.keyWindow(pid: app.pid), let wid = AX.windowID(w) { await StageManager.bringOnStageIfNeeded(w, windowID: wid, pid: app.pid) }
        var capturer = AXCapturer(pid: app.pid)
        let capture = capturer.capture()
        var state = apps[app.pid] ?? AppState()
        if state.windowID != capture.windowID { state.lineage.reset() }   // key window changed → new lineage
        let now = Date()
        let seconds = state.lastObserved.map { Int(now.timeIntervalSince($0)) } ?? 0
        let sentinel = "There has been no change in the accessibility tree for \(seconds) seconds."
        let (body, revision) = state.lineage.render(capture.root, mode: full ? .full : .auto, noChange: sentinel)
        state.windowID = capture.windowID
        state.lastObserved = now
        state.elements = Dictionary(revision.elements.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        state.records = capture.records

        state.screenshotOwner = nil
        var shot: URL?
        if afterAction != .ax, let wid = capture.windowID, let el = capture.window, let frame = AX.frame(el),
           let image = await Screenshot.capture(windowID: wid, frame: frame) {
            shot = Screenshot.writePNG(image)
            if shot != nil { state.screenshotOwner = app }
            state.window = CapturedWindow(windowID: wid, frame: frame, scale: CGFloat(image.width) / max(frame.width, 1))
        } else if let wid = capture.windowID, let el = capture.window, let frame = AX.frame(el) {
            let scale = state.window.flatMap { $0.windowID == wid ? $0.scale : nil }
            state.window = CapturedWindow(windowID: wid, frame: frame, scale: afterAction == .ax ? scale ?? 1 : 1)
        }
        apps[app.pid] = state

        var text = "Computer Use state (CUA App Version: \(Perception.version))\n"
        if capture.windowID != nil { text += "Window: \"\(capture.windowTitle ?? "")\", App: \(app.displayName).\n" }
        return Observation(text: text + body, screenshot: shot, windowID: capture.windowID)
    }

    // MARK: Sessions

    func sessionStarted(pid: pid_t) { apps[pid] = nil }

    func sessionEnded(pid: pid_t) {
        apps[pid] = nil
        settlers[pid] = nil
        if let attribute = enabledAX.removeValue(forKey: pid) {
            AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), attribute as CFString, kCFBooleanFalse)
        }
    }

    /// Chromium and Electron build their AX tree only on request.
    func enableAccessibilityIfNeeded(_ app: ResolvedApp) {
        guard enabledAX[app.pid] == nil, let attribute = Perception.axEnablementAttribute(app) else { return }
        let el = AXUIElementCreateApplication(app.pid)
        if AXUIElementSetAttributeValue(el, attribute as CFString, kCFBooleanTrue) == .success { enabledAX[app.pid] = attribute }
    }

    // MARK: Settle

    /// Quiet for 300 ms (no AX notifications), at least 150 ms after the action, at most 1 s; while a busy
    /// indicator is visible in the key window, up to 5 s total, and once one was seen the UI must also go quiet.
    func settle(_ pid: pid_t, after action: Date?) async {
        if settlers[pid] == nil { settlers[pid] = SettleObserver(pid: pid) }
        let observer = settlers[pid]
        let start = Date()
        let minEnd = (action ?? .distantPast).addingTimeInterval(0.15)
        var sawBusy = false
        while true {
            let now = Date(), elapsed = now.timeIntervalSince(start)
            let quietSince = max(observer?.lastNotification ?? .distantPast, start)
            let quiet = now.timeIntervalSince(quietSince) >= 0.3 && now >= minEnd
            if elapsed >= 5 { return }
            if quiet || (elapsed >= 1 && !sawBusy) {
                if !AXBusy.visible(pid: pid) { return }
                sawBusy = true
                try? await Task.sleep(nanoseconds: 250_000_000)
                continue
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

/// AXObserver on the app element; records when the last notification arrived. Its run-loop source runs on the
/// main run loop (TCUService runs NSApplication), so in plain test processes it simply never fires.
final class SettleObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    private var observer: AXObserver?
    var lastNotification: Date { lock.withLock { last } }

    static let notifications = [kAXValueChangedNotification, kAXTitleChangedNotification, "AXLayoutChanged",
                                kAXCreatedNotification, kAXUIElementDestroyedNotification, kAXFocusedUIElementChangedNotification,
                                kAXSelectedTextChangedNotification, kAXWindowCreatedNotification]

    init(pid: pid_t) {
        var obs: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let me = Unmanaged<SettleObserver>.fromOpaque(refcon).takeUnretainedValue()
            me.lock.withLock { me.last = Date() }
        }
        guard AXObserverCreate(pid, callback, &obs) == .success, let obs else { return }
        observer = obs
        let app = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for n in Self.notifications { AXObserverAddNotification(obs, app, n as CFString, refcon) }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
    }

    deinit {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode) }
    }
}

/// Busy indicators that extend the settle wait: spinners and indeterminate bars (`AXBusyIndicator`), a
/// progress indicator below its maximum, or an element flagged busy (`AXElementBusy` in WebKit: aria-busy and
/// a loading page; `AXBusy`). Bounded breadth-first search of the key window.
enum AXBusy {
    static let attributes = [kAXRoleAttribute, kAXChildrenAttribute, kAXValueAttribute, kAXMaxValueAttribute, "AXElementBusy", "AXBusy"]
    /// A spinner deeper than the first 400 elements is missed; raise if a real app needs it.
    static let maxElements = 400

    static func isBusy(role: String?, value: Double?, maxValue: Double?, flagged: Bool) -> Bool {
        if flagged || role == "AXBusyIndicator" { return true }
        guard role == "AXProgressIndicator" else { return false }
        guard let value else { return true }
        return value < (maxValue ?? 1)   // AppKit bars report 0…1 with no AXMaxValue
    }

    static func visible(pid: pid_t) -> Bool {
        guard let window = AX.keyWindow(pid: pid) else { return false }
        var queue = [window], i = 0
        while i < queue.count, i < maxElements {
            let el = queue[i]; i += 1
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(el, attributes as CFArray, [], &values) == .success,
                  let raw = values as? [AnyObject], raw.count == attributes.count else { continue }
            // Errors come back as AXValue; none of these attributes is a legit AXValue.
            func v(_ i: Int) -> AnyObject? { raw[i] is NSNull || CFGetTypeID(raw[i]) == AXValueGetTypeID() ? nil : raw[i] }
            if isBusy(role: v(0) as? String, value: (v(2) as? NSNumber)?.doubleValue, maxValue: (v(3) as? NSNumber)?.doubleValue,
                      flagged: (v(4) as? NSNumber)?.boolValue == true || (v(5) as? NSNumber)?.boolValue == true) { return true }
            queue += (v(1) as? [AXUIElement]) ?? []
        }
        return false
    }
}

import ApplicationServices
import CoreImage
import CryptoKit
import Darwin
import Foundation
import ScreenCaptureKit
import TCUProtocol

public struct LiveFrame: Sendable {
    public let bounds: CGRect?
    public func displayContext() -> [LiveDisplay] {
        guard let bounds else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetDisplaysWithRect(bounds, 32, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).compactMap { id in
            guard let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else { return nil }
            return LiveDisplay(id: id, window: bounds, display: CGDisplayBounds(id),
                               scale: Double(mode.pixelWidth) / Double(mode.width))
        }.sorted { $0.id < $1.id }
    }

    public let windowID: UInt32
    /// One-use capability for this observation. Never derived from the public option labels.
    public let revision: String
    /// Stable across repeated observations of the same controls and optional picture.
    public let fingerprint: String
    public let options: [String]
    public let image: String?

    public init(windowID: UInt32, revision: String, fingerprint: String, options: [String], image: String? = nil, bounds: CGRect? = nil) {
        self.bounds = bounds
        self.windowID = windowID
        self.revision = revision
        self.fingerprint = fingerprint
        self.options = options
        self.image = image
    }
}

public struct LiveButton: Sendable {
    public let pid: Int32
    public let windowID: UInt32
    public let bounds: CGRect
    public let point: CGPoint
    public let tag: Int64

    static func isOwnClick(type: CGEventType, source: Int64, userData: Int64, tag: Int64) -> Bool {
        type == .leftMouseDown && source == Int64(getpid()) && userData == tag && tag != 0
    }
}

/// Only raised before dispatch. A new decision on a fresh observation is safe.
public enum LiveInvalidation: Error { case changedBeforePress }

private let stale = ServiceError(.invalidRequest, "Live observation expired or changed. Observe again.")
private let captureFailed = ServiceError(.accessibilityError, "Live window capture unavailable.")
private let inaccessible = ServiceError(.accessibilityError, "Cannot verify the live window's accessibility state.")

struct LiveScope: Equatable, Encodable {
    let pid: Int32
    let started: UInt64
    let windowID: UInt32

    static func current(_ pid: Int32) throws -> (LiveScope, AXUIElement, CGRect) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              let window = AX.keyWindow(pid: pid), let id = AX.windowID(window),
              let frame = AX.frame(window), !frame.isEmpty,
              AX.attr(window, kAXMinimizedAttribute) as Bool? != true else { throw inaccessible }
        let started = info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
        return (LiveScope(pid: pid, started: started, windowID: id), window, frame)
    }
}

struct LiveControl: Encodable {
    let role: String
    let label: String
    let rect: CGRect
    let selected: Bool?
    let expanded: Bool?

    static let roles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXMenuItem", "AXLink", "AXDisclosureTriangle", "AXTab", "AXSwitch",
    ]

    static func label(role: String, title: String?, enabled: Bool, rect: CGRect?, clip: CGRect) -> String? {
        guard roles.contains(role), enabled, let rect, !rect.isEmpty, clip.contains(rect),
              let title = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty, title.count <= 160, title.rangeOfCharacter(from: .controlCharacters) == nil
        else { return nil }
        return title
    }
}

struct LiveState: Encodable {
    let scope: LiveScope
    let bounds: CGRect
    var controls: [LiveControl]
    var picture: String?

    func fingerprint() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(self))).base64EncodedString()
    }
}

/// Only named AXPress controls in this window. No app menu bar, text values, selection or clipboard.
private struct LiveTree {
    var state: LiveState
    var elements: [AXUIElement] = []
    var containsWebArea = false
    private let deadline = ContinuousClock.now + .seconds(2)
    private var remaining = 1000

    init(scope: LiveScope, window: AXUIElement, bounds: CGRect) throws {
        state = LiveState(scope: scope, bounds: bounds, controls: [])
        try visit(window, clip: bounds, depth: 0)
    }

    private static let attributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXEnabledAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXSelectedAttribute,
        kAXExpandedAttribute, "AXHidden", kAXVisibleChildrenAttribute, kAXChildrenAttribute,
    ]

    private mutating func visit(_ element: AXUIElement, clip: CGRect, depth: Int) throws {
        try Task.checkCancellation()
        remaining -= 1
        guard remaining >= 0, depth < 64, ContinuousClock.now < deadline else { throw inaccessible }
        var attrs: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, Self.attributes as CFArray, [], &attrs) == .success,
              let values = attrs as? [AnyObject], values.count == Self.attributes.count,
              let role = values[0] as? String else { throw inaccessible }
        if values[9] as? Bool == true { return }
        // Browser-origin policy is enforced separately. Never walk embedded web content.
        if role == "AXWebArea" {
            containsWebArea = true
            return
        }
        if role == "AXSecureTextField" || values[1] as? String == "AXSecureTextField" {
            throw ServiceError(.appNotAllowed, "Secure input in the live window.")
        }
        let rect = AX.rect(position: values[5], size: values[6])
        let enabled = values[4] as? Bool != false
        if enabled, let rect,
           let label = LiveControl.label(role: role, title: (values[2] as? String)?.nonEmpty ?? values[3] as? String,
                                         enabled: enabled, rect: rect, clip: clip) {
            var names: CFArray?
            var pid: pid_t = 0
            if AXUIElementGetPid(element, &pid) == .success, pid == state.scope.pid,
               AX.windowID(element) == state.scope.windowID,
               AXUIElementCopyActionNames(element, &names) == .success,
               (names as? [String])?.contains(kAXPressAction) == true {
                state.controls.append(LiveControl(role: role, label: label, rect: rect,
                                                  selected: values[7] as? Bool, expanded: values[8] as? Bool))
                elements.append(element)
            }
        }
        guard enabled else { return }
        let visible = rect.map { $0.intersection(clip) } ?? clip
        guard !visible.isEmpty else { return }
        let children = (values[10] as? [AXUIElement]) ?? (values[11] as? [AXUIElement]) ?? []
        for child in children { try visit(child, clip: visible, depth: depth + 1) }
    }
}

/// A listen-only tap scoped to the target process. Store a single bit, never pointer coordinates.
/// An intervention ends the run even if the app returns to an identical UI.
private final class LiveClicks {
    private final class Flag: @unchecked Sendable {
        let lock = NSLock()
        let tag = Int64.random(in: 1 ... Int64.max)
        var interrupted = false
    }
    private let flag = Flag()
    var tag: Int64 { flag.tag }
    private let tap: CFMachPort

    init(pid: Int32) throws {
        let events: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = events.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            if let context {
                let flag = Unmanaged<Flag>.fromOpaque(context).takeUnretainedValue()
                if !LiveButton.isOwnClick(type: type, source: event.getIntegerValueField(.eventSourceUnixProcessID),
                                          userData: event.getIntegerValueField(.eventSourceUserData), tag: flag.tag) {
                    flag.lock.withLock { flag.interrupted = true }
                }
            }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreateForPid(pid: pid, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: callback, userInfo: Unmanaged.passUnretained(flag).toOpaque())
        else { throw ServiceError(.permissionsNotGranted, "Cannot monitor takeover of the live app.") }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    func check() throws {
        guard CGEvent.tapIsEnabled(tap: tap), !flag.lock.withLock({ flag.interrupted }) else {
            throw ServiceError(.userStoppedSession, "The user took control of the live app.")
        }
    }

    deinit {
        CFMachPortInvalidate(tap)
        // A main-loop callback may already be using the unretained reference.
        DispatchQueue.main.async { [flag] in withExtendedLifetime(flag) {} }
    }
}

/// The SDK callbacks may run off actor. Keep exactly one complete sample and no historical images.
private final class LivePictures: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "tcu.live.window")
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var failed = false
    private let context = CIContext(options: [.cacheIntermediates: false])

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        lock.withLock { failed = true; latest = nil }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let meta = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = meta[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return }
        lock.withLock {
            guard !failed, status != .idle else { return }
            latest = status == .complete ? CMSampleBufferGetImageBuffer(sample) : nil
        }
    }

    func sample() throws -> CVPixelBuffer? {
        try lock.withLock {
            guard !failed else { throw captureFailed }
            return latest
        }
    }

    func jpeg() throws -> Data {
        guard let buffer = try sample() else { throw captureFailed }
        guard let jpeg = context.jpegRepresentation(of: CIImage(cvPixelBuffer: buffer), colorSpace: CGColorSpaceCreateDeviceRGB())
        else { throw captureFailed }
        return jpeg
    }
}

struct LiveTicket {
    let revision = UUID().uuidString
    let fingerprint: String
    let notification: Date?
    let issued: ContinuousClock.Instant

    func valid(_ value: String, notification: Date?, now: ContinuousClock.Instant = .now) -> Bool {
        revision == value && now < issued + .seconds(3) && self.notification == notification
    }
}

/// One instance per authorized window. Stop discards the ticket synchronously before awaiting capture teardown.
public actor LiveMonitor {
    private var scope: LiveScope?
    private var stream: SCStream?
    private var pictures: LivePictures?
    private var observer: SettleObserver?
    private var clicks: LiveClicks?
    private var pending: (ticket: LiveTicket, elements: [AXUIElement])?
    private var generation = 0
    private var observing = false

    private let fastButton: (@Sendable (LiveButton) throws -> Void)?

    public init(fastButton: (@Sendable (LiveButton) throws -> Void)? = nil) {
        self.fastButton = fastButton
    }

    public func observe(pid: Int32, includeImage: Bool) async throws -> LiveFrame {
        guard !observing else { throw stale }
        observing = true
        defer { observing = false }
        pending = nil
        let token = generation
        do {
            let (target, _, bounds) = try LiveScope.current(pid)
            guard scope == nil || scope == target else { throw stale }
            scope = target
            if clicks == nil { clicks = try LiveClicks(pid: pid) }
            try clicks?.check()
            if observer == nil { observer = SettleObserver(pid: pid) }
            if includeImage && pictures == nil { try await start(target, size: bounds.size, token: token) }
            if !includeImage && stream != nil { await closeStream() }
            guard token == generation else { throw stale }
            if let pictures {
                let limit = ContinuousClock.now + .seconds(2)
                while try pictures.sample() == nil {
                    guard ContinuousClock.now < limit else { throw captureFailed }
                    try await Task.sleep(for: .milliseconds(16))
                    guard token == generation else { throw stale }
                }
            }
            // Rendering can deliver a late AX notification during enumeration. Only repeat the
            // read. A changed window, failed scope check or human intervention remains terminal.
            for _ in 0..<3 {
                try Task.checkCancellation()
                let issued = ContinuousClock.now
                let stamp = observer?.lastNotification
                let (tree, data) = try read(target)
                let hash = try tree.state.fingerprint()
                try clicks?.check()
                let ticket = LiveTicket(fingerprint: hash, notification: stamp, issued: issued)
                guard ticket.valid(ticket.revision, notification: observer?.lastNotification) else { continue }
                pending = (ticket, tree.elements)
                return LiveFrame(windowID: target.windowID, revision: ticket.revision, fingerprint: hash,
                                 options: tree.state.controls.map(\.label), image: data?.base64EncodedString(), bounds: tree.state.bounds)
            }
            throw stale
        } catch {
            if generation == token { await closeStream() }
            throw error
        }
    }

    private func read(_ target: LiveScope) throws -> (LiveTree, Data?) {
        let (current, window, bounds) = try LiveScope.current(target.pid)
        guard current == target else { throw stale }
        var tree = try LiveTree(scope: current, window: window, bounds: bounds)
        var data: Data?
        if let pictures {
            guard !tree.containsWebArea else {
                throw ServiceError(.appNotAllowed, "Live images cannot include embedded web content.")
            }
            let jpeg = try pictures.jpeg()
            data = jpeg
            tree.state.picture = Data(SHA256.hash(data: jpeg)).base64EncodedString()
        }
        let (after, key, rect) = try LiveScope.current(target.pid)
        guard after == target, CFEqual(window, key), bounds == rect else { throw stale }
        return (tree, data)
    }

    public func changed(revision: String) async throws -> Bool {
        guard let pending, let scope, pending.ticket.revision == revision else { return true }
        var changed = true
        defer { if changed { self.pending = nil } }
        try clicks?.check()
        guard pending.ticket.valid(revision, notification: observer?.lastNotification) else { return true }
        let (tree, _) = try read(scope)
        changed = try tree.state.fingerprint() != pending.ticket.fingerprint ||
            tree.elements != pending.elements ||
            !pending.ticket.valid(revision, notification: observer?.lastNotification)
        try clicks?.check()
        return changed
    }

    public func press(index: Int, revision: String, allowed: @Sendable () -> Bool = { true }) async throws {
        guard let pending, let scope, pending.ticket.revision == revision else { throw stale }
        self.pending = nil
        try clicks?.check()
        var timing = LiveTiming()
        guard pending.elements.indices.contains(index), allowed() else { throw stale }
        guard pending.ticket.valid(revision, notification: observer?.lastNotification) else {
            throw LiveInvalidation.changedBeforePress
        }
        let (tree, _) = try read(scope)
        try Task.checkCancellation()
        guard try tree.state.fingerprint() == pending.ticket.fingerprint, tree.elements == pending.elements,
              pending.ticket.valid(revision, notification: observer?.lastNotification) else {
            throw LiveInvalidation.changedBeforePress
        }
        if let fastButton, let clicks, tree.state.controls[index].role == "AXButton" {
            let rect = tree.state.controls[index].rect
            let point = CGPoint(x: rect.midX, y: rect.midY)
            var hit: AXUIElement?
            let status = AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(scope.pid),
                                                         Float(point.x), Float(point.y), &hit)
            let (current, _, bounds) = try LiveScope.current(scope.pid)
            guard current == scope, bounds == tree.state.bounds, AX.frame(pending.elements[index]) == rect,
                  pending.ticket.valid(revision, notification: observer?.lastNotification) else {
                throw LiveInvalidation.changedBeforePress
            }
            if status == .success, let hit, CFEqual(hit, pending.elements[index]), AX.windowID(hit) == scope.windowID {
                let button = LiveButton(pid: scope.pid, windowID: scope.windowID, bounds: bounds, point: point, tag: clicks.tag)
                timing.record("revalidate")
                try Task.checkCancellation()
                try clicks.check()
                guard allowed() else { throw stale }
                // Once the hook is entered, delivery is uncertain even on failure. Never retry via AX.
                defer { timing.record("fastButton") }
                do { return try fastButton(button) }
                catch is LiveInvalidation {
                    throw ServiceError(.accessibilityError, "Live button delivery is uncertain. Do not retry automatically.")
                }
            }
        }
        try Task.checkCancellation()
        guard allowed() else { throw stale }
        try clicks?.check()
        timing.record("revalidate")
        defer { timing.record("AXPress") }
        guard AXUIElementPerformAction(pending.elements[index], kAXPressAction as CFString) == .success else {
            throw ServiceError(.accessibilityError, "Live press could not be confirmed. Do not retry automatically.")
        }
    }

    private func start(_ target: LiveScope, size: CGSize, token: Int) async throws {
        guard CGPreflightScreenCaptureAccess() else { throw captureFailed }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard generation == token, let window = content.windows.first(where: {
            $0.windowID == target.windowID && $0.owningApplication?.processID == target.pid
        }) else { throw captureFailed }
        let cfg = SCStreamConfiguration()
        let scale = min(1, 1280 / max(size.width, size.height))
        cfg.width = max(1, Int(size.width * scale))
        cfg.height = max(1, Int(size.height * scale))
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        cfg.showsCursor = false
        cfg.ignoreShadowsSingleWindow = true
        cfg.queueDepth = 3
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        let sink = LivePictures()
        let capture = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: cfg, delegate: sink)
        try capture.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.queue)
        try await capture.startCapture()
        guard generation == token else {
            try? await capture.stopCapture()
            throw stale
        }
        stream = capture
        pictures = sink
    }

    private func closeStream() async {
        let active = stream
        stream = nil
        pictures = nil
        try? await active?.stopCapture()
    }

    public func stop() async {
        generation &+= 1
        pending = nil
        scope = nil
        observer = nil
        clicks = nil
        await closeStream()
    }
}

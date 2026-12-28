import AppKit
import ApplicationServices
import CoreGraphics
import TCUProtocol
import TCUDeskSPI

/// SkyLight symbols desks use, each optional (dlsym).
enum DeskSPI {
    nonisolated(unsafe) private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static func sym<T>(_ name: String, as: T.Type) -> T? {
        guard let p = dlsym(skyLight, name) ?? dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }
    typealias MainConnection = @convention(c) () -> Int32
    typealias CopyManagedDisplaySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
    typealias ProcessAssignToSpace = @convention(c) (Int32, pid_t, UInt64) -> Int32

    typealias AXWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    static let axWindow = sym("_AXUIElementGetWindow", as: AXWindow.self)
    static let mainConnection = sym("SLSMainConnectionID", as: MainConnection.self)
    /// [{"Display Identifier": uuid, "Current Space": {"id64": n}, …}] per display.
    static let copyManagedDisplaySpaces = sym("SLSCopyManagedDisplaySpaces", as: CopyManagedDisplaySpaces.self)
    /// Puts a process on a Space: its new windows, panels and sheets open there.
    static let processAssignToSpace = sym("SLSProcessAssignToSpace", as: ProcessAssignToSpace.self)
    static var cid: Int32 { mainConnection?() ?? 0 }
}

/// The real desk driver: private CGVirtualDisplay (TCUDeskSPI), Quartz display configuration, SkyLight spaces, AX
/// window moves and the pointer fence. Needs a running AppKit event loop (display notifications arrive through it).
@MainActor public final class LiveDeskDriver: DeskDriver {
    public init() {}

    public var available: Bool {
        TCUDeskVirtualDisplayAvailable() && DeskSPI.processAssignToSpace != nil && DeskSPI.copyManagedDisplaySpaces != nil
    }

    /// A Retina desk (2x backing, `size` points) when the window server gives one, with one more try after a short
    /// pause (a display released moments ago can still be going away); only then a 1x desk, tried the same way.
    public func createDisplay(slot: Int, size: CGSize, onTerminate: @escaping @MainActor () -> Void) async -> DeskDisplayHandle? {
        for hiDPI in [true, false] {
            for attempt in 0..<2 {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(400)) }
                if let h = await create(slot: slot, size: size, hiDPI: hiDPI, onTerminate: onTerminate) { return h }
            }
        }
        return nil
    }

    private func create(slot: Int, size: CGSize, hiDPI: Bool, onTerminate: @escaping @MainActor () -> Void) async -> DeskDisplayHandle? {
        // An autorelease pool so a failed create leaves nothing behind in a pool that drains late.
        let display: NSObject? = autoreleasepool {
            TCUDeskVirtualDisplayCreate(DeskText.displayName(slot: slot), DeskDisplay.vendorID, DeskDisplay.productID,
                                        UInt32(slot), UInt32(size.width), UInt32(size.height), hiDPI, .main) {
                MainActor.assumeIsolated { onTerminate() }
            }
        }
        guard let display else { return nil }
        let id = TCUDeskVirtualDisplayID(display)
        let handle = DeskDisplayHandle(id: id, keepAlive: display)
        // ~0.1 s to appear, then its Space.
        let ready = await Self.wait(3) { [self] in self.bounds(of: id) != nil && self.currentSpace(of: id) != nil }
        guard id != 0, ready else { release(handle); return nil }
        // The mode: `size` points, 2x backing when HiDPI (desk geometry is in points either way).
        let modes = Self.modes(id)
        guard let i = DeskGeometry.pick(modes.map(\.0), size: size, scale: hiDPI ? DeskGeometry.scale : 1) else {
            release(handle); return nil
        }
        let current = CGDisplayCopyDisplayMode(id)
        if current.map({ $0.width != modes[i].0.width || $0.pixelWidth != modes[i].0.pixelWidth }) ?? true {
            var config: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&config) == .success {
                CGConfigureDisplayWithDisplayMode(config, id, modes[i].1, nil)
                _ = CGCompleteDisplayConfiguration(config, .forSession)
            }
        }
        let settled = await Self.wait(2) { CGDisplayBounds(id).size == size && self.currentSpace(of: id) != nil }
        guard settled else { release(handle); return nil }
        handle.scale = CGDisplayCopyDisplayMode(id).map { CGFloat($0.pixelWidth) / CGFloat(max($0.width, 1)) } ?? 1
        return handle
    }

    /// Every mode of display `id`, HiDPI duplicates included.
    static func modes(_ id: CGDirectDisplayID) -> [(DeskGeometry.Mode, CGDisplayMode)] {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let all = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
        return all.map { (DeskGeometry.Mode(width: $0.width, height: $0.height, pixelWidth: $0.pixelWidth, pixelHeight: $0.pixelHeight), $0) }
    }

    public func release(_ handle: DeskDisplayHandle) {
        autoreleasepool { handle.keepAlive = nil }
    }

    public func physicalDisplays() -> [CGRect] {
        var n: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetActiveDisplayList(n, &ids, &n)
        let main = CGMainDisplayID()
        return ids.prefix(Int(n)).filter { !DeskDisplay.isDesk($0) && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
            .sorted { a, _ in a == main }.map(CGDisplayBounds)
    }

    public func bounds(of id: CGDirectDisplayID) -> CGRect? {
        guard id != 0, CGDisplayIsOnline(id) != 0, CGDisplayIsActive(id) != 0 else { return nil }
        return CGDisplayBounds(id)
    }

    public func park(_ placements: [(id: CGDirectDisplayID, origin: CGPoint)]) async {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return }
        for p in placements { CGConfigureDisplayOrigin(config, p.id, Int32(p.origin.x), Int32(p.origin.y)) }
        // `.forSession`: never written to the user's saved arrangement.
        guard CGCompleteDisplayConfiguration(config, .forSession) == .success else { return }
        _ = await Self.wait(1) { placements.allSatisfy { CGDisplayBounds($0.id).origin == $0.origin } }
    }

    public func currentSpace(of id: CGDirectDisplayID) -> UInt64? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
              let name = CFUUIDCreateString(nil, uuid) as String?,
              let list = DeskSPI.copyManagedDisplaySpaces?(DeskSPI.cid)?.takeRetainedValue() as? [[String: Any]] else { return nil }
        let entry = list.first { ($0["Display Identifier"] as? String)?.caseInsensitiveCompare(name) == .orderedSame }
        return ((entry?["Current Space"] as? [String: Any])?["id64"] as? NSNumber)?.uint64Value
    }

    public func assign(pid: Int32, space: UInt64) {
        _ = DeskSPI.processAssignToSpace?(DeskSPI.cid, pid, space)
    }

    @discardableResult
    public func moveWindows(of pid: Int32, into area: CGRect) -> Int {
        var moved = 0
        for w in Self.axWindows(pid) {
            guard let size = Self.size(w) else { continue }
            // Already there: one stray window must not re-cascade the ones in place.
            if let at = Self.position(w), area.contains(CGPoint(x: at.x + size.width / 2, y: at.y + size.height / 2)) {
                moved += 1
                continue
            }
            var p = DeskGeometry.cascade(size, index: moved, in: area)
            guard let v = AXValueCreate(.cgPoint, &p),
                  AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) == .success else { continue }
            moved += 1
        }
        return moved
    }

    public func windowFrames(of pids: Set<Int32>) -> [Int32: [CGRect]] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var out: [Int32: [CGRect]] = [:]
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32, pids.contains(pid), (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
                  r.width > 40, r.height > 40 else { continue }
            out[pid, default: []].append(r)
        }
        return out
    }

    public func waitForWindows(of pid: Int32) async {
        _ = await Self.wait(2) { !Self.axWindows(pid).isEmpty }
    }

    public func windowOwners(in area: CGRect) -> Set<Int32> {
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(list.compactMap { w -> Int32? in
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != getpid(),
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
                  r.width > 2, r.height > 2, area.intersects(r) else { return nil }
            return pid
        })
    }

    public func setFence(desks: [CGRect], physical: [CGRect]) { PointerFence.set(desks: desks, physical: physical) }

    public func frontmost() -> Int32? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    /// Re-fronts a pid (TCUActions' SkyLight front call, given by the service); NSWorkspace activation without it.
    public var setFront: (@Sendable (Int32) -> Bool)?

    public func activate(_ pid: Int32) {
        if setFront?(pid) == true { return }
        guard let url = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: config)
    }

    /// User-requested activation. Unlike focus repair, this also restores a hidden or
    /// minimized window, preferring the one the user was watching in the viewer.
    public func reveal(_ pid: Int32, windowID: CGWindowID?) {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        if app.isHidden { app.unhide() }
        let windows = Self.axWindows(pid)
        let target = windowID.flatMap { id in
            windows.first { w in
                var number: CGWindowID = 0
                return DeskSPI.axWindow?(w, &number) == .success && number == id
            }
        } ?? windows.first
        if let target {
            AXUIElementSetAttributeValue(target, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        activate(pid)
        if let target { AXUIElementPerformAction(target, kAXRaiseAction as CFString) }
    }

    public func frontOther(than pid: Int32, excluding: Set<Int32>) {
        guard let other = Self.topApp(excluding: excluding.union([pid])) else { return }
        ExpectedActivations.shared.expect(pid: other, for: 2)
        activate(other)
    }

    public func appInfo(_ pid: Int32) -> (bundleID: String, name: String)? {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        return (app.bundleIdentifier ?? "", app.localizedName ?? app.bundleIdentifier ?? "pid \(pid)")
    }

    public func isAlive(_ pid: Int32) -> Bool {
        NSRunningApplication(processIdentifier: pid).map { !$0.isTerminated } ?? false
    }

    // MARK: Helpers

    /// Owner of the topmost normal window on a user display, skipping `excluding` and this process.
    public static func topApp(excluding: Set<Int32>) -> Int32? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != getpid(), !excluding.contains(pid),
                  (w[kCGWindowLayer as String] as? Int) == 0, (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
                  r.width > 40, r.height > 40, !DeskDisplay.contains(CGPoint(x: r.midX, y: r.midY)),
                  NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular else { continue }
            return pid
        }
        return nil
    }

    static func axWindows(_ pid: Int32) -> [AXUIElement] {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &v)
        return v as? [AXUIElement] ?? []
    }

    static func position(_ w: AXUIElement) -> CGPoint? {
        var v: CFTypeRef?
        var p = CGPoint.zero
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetValue(v as! AXValue, .cgPoint, &p) else { return nil }
        return p
    }

    static func size(_ w: AXUIElement) -> CGSize? {
        var v: CFTypeRef?
        var s = CGSize.zero
        guard AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetValue(v as! AXValue, .cgSize, &s) else { return nil }
        return s
    }

    /// Polls `condition` every 10 ms on the main actor (the run loop keeps turning) for up to `seconds`.
    static func wait(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

/// Keeps the user's pointer off the desks: a HID-level tap that, when a move or drag lands on a desk, puts the
/// pointer back on the nearest user display (the corner a desk touches is crossable; SLSSetCursorRegionLock does not
/// hold it). On its own thread, so a busy main thread never stalls the user's mouse. Installed only while a desk exists.
enum PointerFence {
    private struct Shape { var desks: [CGRect] = []; var physical: [CGRect] = [] }
    nonisolated(unsafe) private static var shape = Shape()
    nonisolated(unsafe) private static var tap: CFMachPort?
    private static let lock = NSLock()

    static func set(desks: [CGRect], physical: [CGRect]) {
        lock.withLock { shape = Shape(desks: desks, physical: physical) }
        if desks.isEmpty { remove() } else { install() }
    }

    private static func install() {
        guard lock.withLock({ tap == nil }) else { return }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask, callback: callback, userInfo: nil) else {
            FileHandle.standardError.write(Data("TCUService: \(DeskText.noun.lowercased()) pointer fence: no event tap\n".utf8))
            return
        }
        lock.withLock { tap = port }
        CFRunLoopAddSource(thread, CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private static func remove() {
        guard let port = lock.withLock({ () -> CFMachPort? in defer { tap = nil }; return tap }) else { return }
        CGEvent.tapEnable(tap: port, enable: false)
        CFMachPortInvalidate(port)
    }

    private static let callback: CGEventTapCallBack = { _, type, event, _ in
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = PointerFence.lock.withLock({ PointerFence.tap }) { CGEvent.tapEnable(tap: port, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let s = PointerFence.lock.withLock { PointerFence.shape }
        if let q = DeskGeometry.clamp(event.location, desks: s.desks, physical: s.physical) {
            event.location = q
            CGWarpMouseCursorPosition(q)
            CGAssociateMouseAndMouseCursorPosition(1)  // no post-warp freeze of the user's mouse
        }
        return Unmanaged.passUnretained(event)
    }

    nonisolated(unsafe) private static let thread: CFRunLoop = {
        let ready = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var loop: CFRunLoop!
        let t = Thread {
            loop = CFRunLoopGetCurrent()
            var ctx = CFRunLoopSourceContext()
            CFRunLoopAddSource(loop, CFRunLoopSourceCreate(nil, 0, &ctx), .commonModes)  // keeps the loop alive
            ready.signal()
            CFRunLoopRun()
        }
        t.name = "tcu.desk.fence"
        t.start()
        ready.wait()
        return loop
    }()
}

/// SIGTERM / SIGINT / SIGHUP while desks exist: windows off the desks, then exit (default handling would kill the
/// process with windows inside, which the window server then strands). Installed with the first desk.
@MainActor enum DeskSignals {
    private static var sources: [DispatchSourceSignal] = []

    static func install(_ evacuate: @escaping @MainActor () -> Void) {
        guard sources.isEmpty else { return }
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler {
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { MainActor.assumeIsolated { evacuate() }; done.signal() }
                _ = done.wait(timeout: .now() + 2)  // a hung main thread must not make the service unkillable
                exit(0)
            }
            source.resume()
            sources.append(source)
        }
    }
}

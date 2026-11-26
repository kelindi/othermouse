import ApplicationServices
import CoreGraphics
import Darwin

/// Private symbols used by the input recipes, resolved with plain dlsym; each is optional.
/// SkyLight names are tried before the CoreGraphics/CPS aliases (on macOS 26 they are the same function).
/// Only the symbols TCUActions calls; capture/window SPIs live with their users (perception, overlay).
enum SPI {
    nonisolated(unsafe) private static let skyLight: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    private static func sym<T>(_ names: String..., as: T.Type) -> T? {
        for name in names {
            if let p = dlsym(skyLight, name) ?? dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */, name) {
                return unsafeBitCast(p, to: T.self)
            }
        }
        return nil
    }

    typealias SetWindowLocationFn = @convention(c) (CGEvent, CGPoint) -> Void
    typealias SetFrontProcessFn = @convention(c) (UnsafePointer<ProcessSerialNumber>, UInt32, UInt32) -> OSStatus
    typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    typealias AXGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    typealias AXGetActualPidFn = @convention(c) (AXUIElement, UnsafeMutablePointer<pid_t>) -> AXError

    /// Window-local (top-left origin) location of a mouse/scroll event; AppKit derives `locationInWindow` from it.
    static let setWindowLocation = sym("CGEventSetWindowLocation", as: SetWindowLocationFn.self)
    /// `(&psn, windowID, options)`; options `causedByUser = 0x200`, `dontUnhide = 0x800`.
    static let setFrontProcessWithOptions = sym("_SLPSSetFrontProcessWithOptions", "_CPSSetFrontProcessWithOptions",
                                                as: SetFrontProcessFn.self)
    static let getProcessForPID = sym("GetProcessForPID", as: GetProcessForPIDFn.self)
    static let axGetWindow = sym("_AXUIElementGetWindow", as: AXGetWindowFn.self)
    static let axGetActualPid = sym("_AXUIElementGetActualPid", as: AXGetActualPidFn.self)

    static func windowID(of element: AXUIElement) -> CGWindowID? {
        var wid: CGWindowID = 0
        guard let f = axGetWindow, f(element, &wid) == .success, wid != 0 else { return nil }
        return wid
    }

    /// The process that really hosts `element` (web content, ViewBridge views), else the app pid.
    static func actualPid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        if let f = axGetActualPid, f(element, &pid) == .success, pid > 0 { return pid }
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    /// Brings `pid` to the front for real (only for the focus-steal fallback; never for normal actions).
    @discardableResult
    static func setFront(pid: pid_t, windowID: CGWindowID = 0, options: UInt32 = 0x200) -> Bool {
        var psn = ProcessSerialNumber()
        guard let get = getProcessForPID, let set = setFrontProcessWithOptions, get(pid, &psn) == noErr else { return false }
        return set(&psn, windowID, options) == noErr
    }
}

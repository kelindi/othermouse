import ApplicationServices
import CoreGraphics
import Foundation

/// Private symbols resolved with dlopen + dlsym, each optional.
enum SPI {
    private static func sym<T>(_ lib: String, _ name: String, as: T.Type) -> T? {
        guard let h = dlopen(lib, RTLD_LAZY), let p = dlsym(h, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }
    static let skyLight = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
    static let hiServices = "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices"

    typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    typealias MainConnection = @convention(c) () -> Int32
    typealias CaptureList = @convention(c) (Int32, UnsafePointer<CGWindowID>, Int32, CGRect, UInt32) -> Unmanaged<CFArray>?
    typealias AssociatedWindows = @convention(c) (Int32, CGWindowID) -> Unmanaged<CFArray>?

    static let axGetWindow = sym(hiServices, "_AXUIElementGetWindow", as: GetWindow.self)
    static let mainConnection = sym(skyLight, "SLSMainConnectionID", as: MainConnection.self)
    static let captureWindowList = sym(skyLight, "SLSHWCaptureWindowListInRect", as: CaptureList.self)
    static let associatedWindows = sym(skyLight, "SLSCopyAssociatedWindows", as: AssociatedWindows.self)

    /// `AXError AXUIElementCopyHierarchy(root, attributeNames, options, &result)`; result is a CFDictionary keyed by
    /// AXUIElement.
    typealias CopyHierarchy = @convention(c) (AXUIElement, CFArray, CFDictionary?, UnsafeMutablePointer<Unmanaged<CFTypeRef>?>) -> AXError
    static let axCopyHierarchy = sym(hiServices, "AXUIElementCopyHierarchy", as: CopyHierarchy.self)

    /// A `CFStringRef` global exported by a framework (option/result keys).
    static func string(_ lib: String, _ name: String) -> CFString? {
        guard let h = dlopen(lib, RTLD_LAZY), let p = dlsym(h, name) else { return nil }
        return p.assumingMemoryBound(to: CFString.self).pointee
    }

    typealias UpdateLock = @convention(c) (Int32) -> Int32
    static let disableUpdate = sym(skyLight, "SLSDisableUpdate", as: UpdateLock.self)
    static let reenableUpdate = sym(skyLight, "SLSReenableUpdate", as: UpdateLock.self)
}

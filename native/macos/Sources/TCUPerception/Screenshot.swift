import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Window screenshots: SkyLight capture of the window plus its associated windows (sheets,
/// popovers, menus) at nominal resolution, so 1 image pixel = 1 window point; ScreenCaptureKit fallback.
enum Screenshot {
    static let nominalResolution: UInt32 = 0x200
    static let ignoreGlobalClipShape: UInt32 = 0x800
    static var directory: URL { FileManager.default.temporaryDirectory.appendingPathComponent("tcu-shots", isDirectory: true) }
    static let maxAge: TimeInterval = 600

    /// `frame` is the window frame in global points, top-left origin.
    static func capture(windowID: CGWindowID, frame: CGRect) async -> CGImage? {
        if let img = skyLight(windowID: windowID, frame: frame) { return img }
        return await screenCaptureKit(windowID: windowID)
    }

    static func skyLight(windowID: CGWindowID, frame: CGRect) -> CGImage? {
        guard let main = SPI.mainConnection, let capture = SPI.captureWindowList else { return nil }
        let cid = main()
        var ids = [windowID]
        if let assoc = SPI.associatedWindows?(cid, windowID)?.takeRetainedValue() as? [NSNumber] {
            ids += assoc.map { CGWindowID($0.uint32Value) }.filter { $0 != windowID }
        }
        guard let arr = ids.withUnsafeBufferPointer({ capture(cid, $0.baseAddress!, Int32($0.count), frame,
                                                              nominalResolution | ignoreGlobalClipShape) })?
            .takeRetainedValue() as? [CGImage], let first = arr.first else { return nil }
        if arr.count == 1 { return first }
        // Composite in order onto one canvas the size of the first image.
        guard let ctx = CGContext(data: nil, width: first.width, height: first.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return first }
        let rect = CGRect(x: 0, y: 0, width: first.width, height: first.height)
        for img in arr { ctx.draw(img, in: rect) }
        return ctx.makeImage() ?? first
    }

    static func screenCaptureKit(windowID: CGWindowID) async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let window = content.windows.first(where: { $0.windowID == windowID }) else { return nil }
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width); config.height = Int(window.frame.height)
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window),
                                                           configuration: config)
    }

    /// Writes `$TMPDIR/tcu-shots/<uuid>.png` and deletes shots older than 10 minutes.
    static func writePNG(_ image: CGImage) -> URL? {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        cleanup()
        let url = directory.appendingPathComponent(UUID().uuidString + ".png")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest) ? url : nil
    }

    static func cleanup(now: Date = Date()) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in files {
            let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(date) > maxAge { try? fm.removeItem(at: f) }
        }
    }
}

/// Stage Manager parks inactive windows in the side strip, off screen: their AX frame and
/// capture are not what the user sees and input to them lands nowhere. A target window that is off screen
/// while Stage Manager is on is raised into the stage with screen updates frozen.
/// Unverified live; `TCU_STAGE_MANAGER_RAISE=0` disables it.
enum StageManager {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["TCU_STAGE_MANAGER_RAISE"] != "0"
            && (CFPreferencesCopyAppValue("GloballyEnabled" as CFString, "com.apple.WindowManager" as CFString) as? Bool) == true
    }

    static func onScreenWindowIDs() -> Set<CGWindowID> {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(info.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value })
    }

    /// Minimized windows and hidden apps (sessions launch apps hidden) are off screen too; un-minimizing
    /// or unhiding is not Stage Manager's business.
    static func needsRaise(enabled: Bool, windowID: CGWindowID, minimized: Bool, hidden: Bool, onScreen: Set<CGWindowID>) -> Bool {
        enabled && !minimized && !hidden && !onScreen.contains(windowID)
    }

    static func bringOnStageIfNeeded(_ window: AXUIElement, windowID: CGWindowID, pid: pid_t) async {
        guard isEnabled, needsRaise(enabled: true, windowID: windowID, minimized: AX.attr(window, kAXMinimizedAttribute) == true,
                                    hidden: NSRunningApplication(processIdentifier: pid)?.isHidden == true,
                                    onScreen: onScreenWindowIDs()) else { return }
        let cid = SPI.mainConnection?()
        if let cid { _ = SPI.disableUpdate?(cid) }
        defer { if let cid { _ = SPI.reenableUpdate?(cid) } }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        for _ in 0..<10 where !onScreenWindowIDs().contains(windowID) { try? await Task.sleep(nanoseconds: 50_000_000) }
    }
}

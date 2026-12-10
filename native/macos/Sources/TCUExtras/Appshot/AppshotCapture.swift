import AppKit
import TCUPerception
import TCUPolicy
import TCUProtocol
import ScreenCaptureKit
import UniformTypeIdentifiers

enum Appshot {
    static var root: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tcu/appshots", isDirectory: true) }

    static func isValidRequestID(_ id: String) -> Bool {
        (1...128).contains(id.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    static func grantState(_ p: TCUPermissionsStatus) -> ComputerUseIPCAppStartCaptureResponse.PermissionGrantState {
        switch (p.accessibility, p.screenRecording) {
        case (true, true): .bothGranted
        case (true, false): .accessibilityGranted
        case (false, true): .screenRecordingGranted
        case (false, false): .noneGranted
        }
    }

    /// `app` resolved like every other request; empty means the frontmost app we may capture.
    static func target(_ app: String) throws -> AppTarget {
        if !app.isEmpty { return try AppResolver.resolve(app) }
        guard let path = frontmostCapturable()?.bundleURL?.path, let target = AppResolver.target(atPath: path) else {
            throw ServiceError(.invalidApp, "Could not find an app named ''. Use cua.listApps() and pass a bundle identifier.")
        }
        return target
    }

    /// Owner of the front-most normal window that is not ours, a forbidden target, a terminal or an agent app (so
    /// `tcu appshot` typed in a terminal captures the app behind it).
    static func frontmostCapturable() -> NSRunningApplication? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in windows where (info[kCGWindowLayer as String] as? Int) == 0 {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32, pid != getpid(),
                  let app = NSRunningApplication(processIdentifier: pid), let id = app.bundleIdentifier,
                  !AppPolicy.isForbidden(id), !AppPolicy.terminals.contains(id),
                  !AppPolicy.agentHosts.contains(id) else { continue }
            return app
        }
        return nil
    }

    static func captureFromGesture() async {
        guard let target = try? target("") else { NSSound.beep(); return }
        await capture(target, requestID: UUID().uuidString, animationTarget: nil) { _ in }
    }

    /// metadata → ax_text → screenshot → completed, or failed. Files land in `~/.tcu/appshots/<requestID>/`.
    static func capture(_ target: AppTarget, requestID: String, animationTarget: ComputerUseIPCAppStartCaptureAnimationTarget?,
                        emit: (ComputerUseIPCCaptureUpdate) async -> Void) async {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleIdentifier).first { !$0.isTerminated }
        let app = ComputerUseIPCApp(pid: running?.processIdentifier ?? 0, bundleIdentifier: target.bundleIdentifier, appPath: target.appPath)
        if AppPolicy.evaluate(target).decision != .allowed {
            return await emit(.init(.failed, app: app, failureReason: .blockedByPolicy))
        }
        guard let pid = running?.processIdentifier else {
            return await emit(.init(.failed, app: app, failureReason: .unknownCaptureFailed))
        }
        await emit(.init(.metadata, app: app))

        let dir = root.appendingPathComponent(requestID, isDirectory: true)
        let snapshot = AppshotAX.snapshot(pid: pid, appName: target.displayName)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try snapshot.text.write(to: dir.appendingPathComponent("state.txt"), atomically: true, encoding: .utf8)
        } catch {
            return await emit(.init(.failed, app: app, failureReason: .unknownCaptureFailed))
        }
        await emit(.init(.axText, app: app, text: snapshot.text))

        let png = dir.appendingPathComponent("screenshot.png")
        guard let windowID = snapshot.windowID, let image = await screenshot(windowID: windowID), writePNG(image, to: png) else {
            return await emit(.init(.failed, app: app, failureReason: .screenshotCaptureFailed))
        }
        let shot = ComputerUseIPCScreenshot(url: png, mimeType: "image/png")
        await emit(.init(.screenshot, app: app, screenshot: shot))

        await MainActor.run {
            copyToClipboard(dir)
            AppshotEffects.play(image: image, from: snapshot.frame, to: animationTarget)
        }
        await emit(.init(.completed, app: app, transitionSnapshotURL: png))
    }

    static func copyToClipboard(_ dir: URL) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(dir.path, forType: .string)
        pb.setString(dir.absoluteString, forType: .fileURL)
    }

    /// Public ScreenCaptureKit window capture, no shadow, at the display's pixel scale.
    static func screenshot(windowID: CGWindowID) async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let window = content.windows.first(where: { $0.windowID == windowID }) else { return nil }
        let scale = NSScreen.screens.first { $0.frame.intersects(window.frame) }?.backingScaleFactor ?? 2
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width * scale); config.height = Int(window.frame.height * scale)
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        return try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window),
                                                           configuration: config)
    }

    static func writePNG(_ image: CGImage, to url: URL) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest)
    }
}

/// Full-text AX snapshot of the key window, rendered with perception's public renderer.
/// Unlike get_app_state it keeps whole text-area contents (an attachment wants everything) and never
/// touches session state, element IDs or activity events.
enum AppshotAX {
    struct Snapshot { var text: String; var windowID: CGWindowID?; var frame: CGRect? }

    static let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXRoleDescriptionAttribute, kAXTitleAttribute,
                             kAXDescriptionAttribute, kAXValueAttribute, kAXIdentifierAttribute, kAXHelpAttribute,
                             kAXPlaceholderValueAttribute, kAXURLAttribute, kAXSelectedAttribute, kAXEnabledAttribute,
                             kAXFocusedAttribute, kAXChildrenAttribute, kAXPositionAttribute, kAXSizeAttribute]
    // No web-text rewrite or title-element merging (TCUPerception's AXCapturer is internal); good enough
    // for an attachment. Swap in a public perception capture if one appears.
    static let maxElements = 4000

    static func snapshot(pid: pid_t, appName: String) -> Snapshot {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2)
        let window = element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute)
            ?? (copy(app, kAXWindowsAttribute) as? [AXUIElement])?.first
        var count = 0
        let root = node(window ?? app, count: &count)
        var lineage = AXLineage()
        let body = lineage.render(root, mode: .full).text
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        var text = "Computer Use state (CUA App Version: \(version))\n"
        if let window { text += "Window: \"\(copy(window, kAXTitleAttribute) as? String ?? "")\", App: \(appName).\n" }
        var wid: CGWindowID = 0
        let frame = window.flatMap(frameOf)
        if let window, windowIDSPI?(window, &wid) == .success, wid != 0 {
            return Snapshot(text: text + body, windowID: wid, frame: frame)
        }
        return Snapshot(text: text + body, windowID: window.flatMap { frontWindowID(pid: pid, near: frameOf($0)) }, frame: frame)
    }

    static func node(_ el: AXUIElement, count: inout Int) -> AXNode {
        count += 1
        var values: CFArray?
        AXUIElementCopyMultipleAttributeValues(el, attributes as CFArray, [], &values)
        let raw = (values as? [AnyObject]) ?? []
        func v(_ i: Int) -> AnyObject? {
            guard i < raw.count, !(raw[i] is NSNull), CFGetTypeID(raw[i]) != AXValueGetTypeID()
                    || AXValueGetType(raw[i] as! AXValue) != .axError else { return nil }
            return raw[i]
        }
        var n = AXNode(key: String(CFHash(el)), role: v(0) as? String ?? "AXUnknown")
        n.subrole = v(1) as? String
        n.roleDescription = v(2) as? String
        n.title = v(3) as? String
        n.description = v(4) as? String
        switch v(5) {
        case let s as String: n.value = .string(s)
        case let a as NSAttributedString: n.value = .string(a.string)
        case let num as NSNumber:
            n.value = CFGetTypeID(num) == CFBooleanGetTypeID() ? .bool(num.boolValue) : .number(num.doubleValue)
        default: break
        }
        n.identifier = (v(6) as? String).flatMap { $0.hasPrefix("_NS:") ? nil : $0 }
        n.help = v(7) as? String
        n.placeholderValue = v(8) as? String
        n.url = (v(9) as? URL)?.absoluteString
        n.isSelected = (v(10) as? NSNumber)?.boolValue
        if (v(11) as? NSNumber)?.boolValue == false { n.isEnabled = false }
        if (v(12) as? NSNumber)?.boolValue == true { n.isFocused = true }
        if let p = v(14), let s = v(15), let r = rect(p, s) { n.frame = [r.minX, r.minY, r.width, r.height] }
        let kids = (v(13) as? [AXUIElement]) ?? []
        var children: [AXNode] = []
        for kid in kids.prefix(AXText.maxChildren) where count < maxElements { children.append(node(kid, count: &count)) }
        if !children.isEmpty { n.children = children }
        if kids.count > AXText.maxChildren { n.totalChildren = kids.count }
        return n
    }

    static func copy(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = copy(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func rect(_ position: AnyObject, _ size: AnyObject) -> CGRect? {
        guard CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &pt), AXValueGetValue(size as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    static func frameOf(_ window: AXUIElement) -> CGRect? {
        guard let p = copy(window, kAXPositionAttribute), let s = copy(window, kAXSizeAttribute) else { return nil }
        return rect(p, s)
    }

    /// `_AXUIElementGetWindow` (HIServices SPI).
    static let windowIDSPI: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? = {
        guard let sym = dlsym(dlopen(nil, RTLD_LAZY), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(sym, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self)
    }()

    /// Fallback when the SPI is missing: the app's on-screen layer-0 window with this frame (else its first).
    static func frontWindowID(pid: pid_t, near frame: CGRect?) -> CGWindowID? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let mine = list.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
        let match = mine.first { info in
            guard let frame, let b = info[kCGWindowBounds as String] as? [String: Any],
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { return false }
            return r.integral == frame.integral
        } ?? mine.first
        return (match?[kCGWindowNumber as String] as? NSNumber)?.uint32Value
    }
}

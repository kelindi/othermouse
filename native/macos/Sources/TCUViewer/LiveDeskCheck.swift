import AppKit
import CoreImage
import ApplicationServices
import TCUActions
import TCUDesk
import TCUProtocol

/// The desk viewer, live (`TCUService --desk-demo`, which hands this to the desk demo while its agent session is open):
/// the viewer shows the app from its desk, frames arrive, a click into the video takes control, forwarded clicks
/// press the app's buttons, Esc-style release gives it back, and the move button brings the app here and sends it
/// back. Only Calculator has the button check (it reads its display through AX). Returns PASS/FAIL lines.
extension TCUViewerModule {
    /// `agent`: one agent action on the app (the desk demo's router click), looped in the background for the busy run.
    @MainActor public static func liveDeskCheck(pid: Int32, agent: (@MainActor () async -> Void)? = nil) async -> [(Bool, String)] {
        var out: [(Bool, String)] = []
        func check(_ ok: Bool, _ what: String) { out.append((ok, "viewer: " + what)) }
        func sleep(_ s: Double) async { try? await Task.sleep(for: .milliseconds(Int(s * 1000))) }
        let viewer = ViewerController.shared
        ViewerController.shared.request(mode: .show, app: nil)
        for _ in 0..<30 where viewer.panel?.isVisible != true || viewer.panel?.desk == nil { await sleep(0.1) }
        guard let panel = viewer.panel, panel.isVisible, let desk = panel.desk else {
            check(false, "shows the desk app (screen recording: \(CGPreflightScreenCaptureAccess()))"); return out
        }
        check(!desk.here && DeskDisplay.contains(CGPoint(x: panel.windowBounds.midX, y: panel.windowBounds.midY)),
              "shows \(desk.app) from its desk (\(panel.windowBounds))")
        let before = panel.frameCount
        for _ in 0..<30 where panel.frameCount == before { await sleep(0.1) }
        check(panel.frameCount > before, "desk stream frames arrive (\(panel.frameCount - before))")
        if let f = panel.lastFrame {
            let px = CGSize(width: IOSurfaceGetWidth(f), height: IOSurfaceGetHeight(f)), box = panel.probe.videoBox.size
            print("viewer frame \(px) px for a \(box) pt video (\(String(format: "%.2f", px.width / max(box.width, 1)))x)")
            check(px.width >= box.width * (NSScreen.main?.backingScaleFactor ?? 1) - 2, "frames at the screen's backing scale")
        }
        // With TCU_UI_DEMO_OUT: the frame the viewer shows, as a PNG (desk-live-frame.png), to look at the crop.
        if let dir = ProcessInfo.processInfo.environment["TCU_UI_DEMO_OUT"], let surface = panel.lastFrame {
            let image = CIImage(ioSurface: surface)
            if let cg = CIContext().createCGImage(image, from: image.extent),
               let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("desk-live-frame.png"))
            }
        }

        // Step in with the real mouse (HID events: the pointer really moves, then goes back). Open a chip first,
        // then take control, press the app's buttons and give it back with Esc. Twice: quiet, then while
        // an agent keeps clicking the app every 0.5 s.
        let isCalc = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.calculator"
        for busy in isCalc ? [false, true] : [false] {
            let tag = busy ? " (agent clicking)" : ""
            let loop = busy ? agent.map { act in Task { @MainActor in
                while !Task.isCancelled { await act(); try? await Task.sleep(for: .milliseconds(500)) }
            } } : nil
            defer { loop?.cancel() }
            let p0 = CGEvent(source: nil)?.location ?? .zero
            defer { CGWarpMouseCursorPosition(p0); CGAssociateMouseAndMouseCursorPosition(1) }
            func videoPoint() -> CGPoint {
                let box = panel.probe.videoBox
                return HID.screen(panel, video: CGPoint(x: box.midX, y: box.height * 0.4))
            }
            let compact = panel.canExpand
            HID.move(to: videoPoint())
            await sleep(0.5)
            if compact {
                check(panel.canExpand, "hover leaves the mini preview compact\(tag)")
                if panel.canExpand { HID.click(at: videoPoint()); await sleep(0.3) }
                check(panel.expanded && !panel.isControlling, "opening click only expands the preview\(tag)")
            }
            check(panel.controlPhase == .hint, "expanded preview offers control\(tag) (phase \(panel.controlPhase), card \(panel.cardOnScreen))")
            HID.click(at: videoPoint())
            await sleep(0.5)
            check(panel.isControlling && UserControl.shared.isControlling(pid), "a real click takes control\(tag) (phase \(panel.controlPhase))")
            check(viewer.keysCaptured, "the keyboard goes to the app while controlling\(tag) (session key tap installed)")
            if isCalc {
                for key in ["Clear", "All Clear", "7", "Add", "3", "Equals"] {
                    guard let center = Calc.button(pid, key) else { continue }
                    let v = DeskViewMapping.video(center, box: panel.probe.videoBox, source: panel.windowBounds)
                    HID.click(at: HID.screen(panel, video: v))
                    await sleep(0.25)
                }
                await sleep(0.3)
                let display = Calc.display(pid)
                check(display.hasSuffix("10") && !display.contains("9"), "real clicks on the video pressed 7 + 3 =\(tag) (display: \(display))")
                check(panel.isControlling, "still in control after the clicks\(tag)")
            }
            // Esc, the one key posted at the HID level, and only while the key tap is there to swallow it.
            guard viewer.keysCaptured else { check(false, "Esc test skipped: no key tap\(tag)"); panel.releaseControl(); continue }
            HID.key(53)
            await sleep(0.4)
            check(!panel.isControlling && !UserControl.shared.isControlling, "Esc gives the app back\(tag)")
            if isCalc {
                check(!Calc.display(pid).hasSuffix("0") || Calc.display(pid).hasSuffix("10") || busy,
                      "Esc did not reach the app\(tag)")
            }
        }

        // Programmatic path (the forwarded key, which the live check never types at the HID level).
        panel.setHovered(true)
        if panel.canExpand { panel.videoClicked(); await sleep(0.3) }
        panel.videoClicked()
        await sleep(0.3)
        if isCalc {
            for down in [true, false] {
                if let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: 23, keyDown: down) {
                    UserInput.key(e, pid: pid)
                }
            }
            await sleep(0.3)
            let typed = Calc.display(pid)
            check(typed.hasSuffix("5"), "a forwarded key typed 5 (display: \(typed))")
        }

        panel.releaseControl()
        await sleep(0.2)
        check(!panel.isControlling && !UserControl.shared.isControlling, "release gives the app back")

        // The move button: here, then back.
        panel.onMove?()
        await sleep(1.0)
        check(DeskPlacement.of(pid)?.here == true, "Bring here: the app is on the user's display")
        panel.onMove?()
        await sleep(1.0)
        check(DeskPlacement.of(pid)?.here == false, "Send back: the app is on its desk again")
        ViewerController.shared.request(mode: .auto, app: nil)
        return out
    }

    /// Real input at the HID level (it goes through the window server like the user's own mouse).
    private enum HID {
        /// The global (top-left) point that shows video point `v` of the panel's card.
        @MainActor static func screen(_ panel: ViewerPanel, video v: CGPoint) -> CGPoint {
            let card = panel.videoOnScreen, primaryH = NSScreen.screens.first?.frame.height ?? 0
            return CGPoint(x: card.minX + v.x, y: primaryH - (card.minY + v.y))
        }
        static func post(_ type: CGEventType, _ p: CGPoint) {
            CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: type, mouseCursorPosition: p,
                    mouseButton: .left)?.post(tap: .cghidEventTap)
        }
        static func move(to p: CGPoint) {
            let from = CGEvent(source: nil)?.location ?? p
            for i in 1...8 {  // a short glide, so tracking areas see it arrive
                let f = CGFloat(i) / 8
                post(.mouseMoved, CGPoint(x: from.x + (p.x - from.x) * f, y: from.y + (p.y - from.y) * f))
                usleep(12_000)
            }
        }
        static func click(at p: CGPoint) {
            move(to: p)
            post(.leftMouseDown, p)
            usleep(70_000)
            post(.leftMouseUp, p)
        }
        static func key(_ code: CGKeyCode) {
            for down in [true, false] {
                CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: code, keyDown: down)?
                    .post(tap: .cghidEventTap)
                usleep(40_000)
            }
        }
    }

    /// Calculator through AX: a button's centre (global points) and the display's text.
    private enum Calc {
        static func attr<T>(_ e: AXUIElement, _ name: String) -> T? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v as? T : nil
        }
        static func walk(_ e: AXUIElement, _ depth: Int = 0, _ visit: (AXUIElement) -> Void) {
            guard depth < 40 else { return }
            visit(e)
            let kids = depth == 0 ? (attr(e, kAXWindowsAttribute) as [AXUIElement]?) : (attr(e, kAXChildrenAttribute) as [AXUIElement]?)
            for c in kids ?? [] { walk(c, depth + 1, visit) }
        }
        /// Every window walked as one tree (Calculator lists a small sharing-button window first).
        static func window(_ pid: Int32) -> AXUIElement? { AXUIElementCreateApplication(pid) }

        static func button(_ pid: Int32, _ label: String) -> CGPoint? {
            guard let w = window(pid) else { return nil }
            var found: CGPoint?
            walk(w) { e in
                guard found == nil, (attr(e, kAXRoleAttribute) as String?) == "AXButton",
                      [kAXDescriptionAttribute, kAXTitleAttribute, kAXIdentifierAttribute].contains(where: { (attr(e, $0) as String?) == label }),
                      let pv: AXValue = attr(e, kAXPositionAttribute), let sv: AXValue = attr(e, kAXSizeAttribute) else { return }
                var p = CGPoint.zero, s = CGSize.zero
                AXValueGetValue(pv, .cgPoint, &p); AXValueGetValue(sv, .cgSize, &s)
                found = CGPoint(x: p.x + s.width / 2, y: p.y + s.height / 2)
            }
            return found
        }

        static func display(_ pid: Int32) -> String {
            guard let w = window(pid) else { return "?" }
            var values: [String] = []
            walk(w) { e in
                if (attr(e, kAXRoleAttribute) as String?) == "AXStaticText", let v: String = attr(e, kAXValueAttribute) { values.append(v) }
            }
            return values.joined(separator: "|")
        }
    }
}

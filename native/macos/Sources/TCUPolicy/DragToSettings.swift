import AppKit
import SwiftUI
import TCUOverlay

/// While a Privacy pane is open for a permission that is still off: a small card beside System Settings holding
/// the app's icon, which the user drags into the pane's list (macOS adds and enables the app). It follows the Settings
/// window, shows only while Settings is frontmost, and goes away once the permission is on or Settings closes.
@MainActor
final class DragToSettings {
    static let shared = DragToSettings()
    private var panel: NSPanel?
    private var timer: Timer?
    private var permission: Permission?
    private var granted: () -> Bool = { false }
    private static let settingsID = "com.apple.systempreferences"
    nonisolated static let size = NSSize(width: 372, height: 96)
    nonisolated static let sideSize = NSSize(width: 184, height: 204)
    private var direction: CGFloat?

    func show(for p: Permission, granted: @escaping () -> Bool) {
        permission = p
        self.granted = granted
        if panel == nil { panel = makePanel() }
        direction = nil
        timer?.invalidate()
        var missing = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
            MainActor.assumeIsolated {
                let s = DragToSettings.shared
                if s.granted() { s.hide(); return }
                guard let frame = Self.settingsFrame() else {
                    missing += 1
                    if missing > 25 { s.hide() } else { s.panel?.orderOut(nil) }  // ~5 s to open, then give up
                    return
                }
                missing = 0
                s.place(beside: frame)
            }
        }
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        permission = nil
    }

    // Cocoa coordinates. Prefer a free edge on the display containing most of Settings.
    // With no free edge, stay over the sidebar, clear of the list footer and its +/- controls.
    nonisolated static func placement(for window: NSRect, screens: [NSRect]) -> (origin: NSPoint, angle: CGFloat)? {
        func area(_ screen: NSRect) -> CGFloat {
            let r = screen.intersection(window)
            return r.isNull ? 0 : r.width * r.height
        }
        guard let screen = screens.max(by: { area($0) < area($1) }), area(screen) > 0 else { return nil }
        let w = size.width, h = size.height
        let x = window.midX - w / 2
        func fit(_ x: CGFloat, _ y: CGFloat, _ angle: CGFloat) -> (NSPoint, CGFloat) {
            let card = abs(angle) == 90 ? sideSize : size
            return (NSPoint(x: max(screen.minX, min(x.rounded(), screen.maxX - card.width)),
                            y: max(screen.minY, min(y.rounded(), screen.maxY - card.height))), angle)
        }
        if window.minY - 10 - h >= screen.minY { return fit(x, window.minY - 10 - h, 0) }
        if window.maxY + 10 + h <= screen.maxY { return fit(x, window.maxY + 10, 180) }
        let y = window.intersection(screen).midY - sideSize.height / 2
        if window.minX - 10 - sideSize.width >= screen.minX { return fit(window.minX - 10 - sideSize.width, y, 90) }
        if window.maxX + 10 + sideSize.width <= screen.maxX { return fit(window.maxX + 10, y, -90) }
        return fit(window.minX + 8, y, 90)
    }

    private func place(beside settings: NSRect) {
        guard let panel, let permission else { return }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.settingsID,
              let position = Self.placement(for: settings, screens: NSScreen.screens.map(\.visibleFrame))
        else { panel.orderOut(nil); return }
        if position.angle != direction {
            direction = position.angle
            let card = DragCard(permission: permission, angle: position.angle)
            panel.contentView = NSHostingView(rootView: card)
            panel.setContentSize(card.size)
        }
        panel.setFrameOrigin(position.origin)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        return p
    }

    /// The front System Settings window, in Cocoa coordinates. Window bounds and owners are readable without Screen Recording.
    private static func settingsFrame() -> NSRect? {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: settingsID).first?.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat], let h = b["Height"], h > 200,
                  let top = NSScreen.screens.first?.frame.maxY else { continue }
            return NSRect(x: b["X"] ?? 0, y: top - (b["Y"] ?? 0) - h, width: b["Width"] ?? 0, height: h)
        }
        return nil
    }
}

private struct DragCard: View {
    let permission: Permission
    var angle: CGFloat = 0
    private static let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    private var side: Bool { abs(angle) == 90 }
    var size: CGSize { side ? DragToSettings.sideSize : DragToSettings.size }

    var body: some View {
        let layout = side ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 14))
        layout {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color(cgColor: Brand.violet.cgColor), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                DraggableAppIcon().frame(width: 44, height: 44)
                if !Self.still && angle == 0 { Ghost() }  // a faint copy lifting off the icon: the gesture, shown
            }
            .frame(width: 60, height: 60)
            VStack(alignment: side ? .center : .leading, spacing: 3) {
                Text(permission.title)
                    .font(PolicyStyle.text(13, .semibold)).foregroundStyle(PolicyStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(permission == .screenRecording
                     ? "Use the top list. Turn on \(PolicyStyle.productName), or drag this icon there if it’s missing."
                     : "Turn on \(PolicyStyle.productName). If it’s missing, drag this icon into the list or click + to add it.")
                    .font(PolicyStyle.text(11.5)).foregroundStyle(PolicyStyle.soft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(side ? .center : .leading)
            if !side {
                Spacer(minLength: 0)
                Bounce().rotationEffect(.degrees(angle)).frame(width: 16)
            }
        }
        .padding(.horizontal, 14)
        .frame(width: size.width, height: size.height)
        .background(PolicyStyle.paper, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(PolicyStyle.rule, lineWidth: 1) }
    }

    /// Every 2.2 s the icon's ghost rises 20 pt and fades (ease-out), then waits.
    private struct Ghost: View {
        private let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        var body: some View {
            TimelineView(.animation) { tl in
                let t = tl.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.2) / 0.9
                let k = min(1, t), e = 1 - pow(1 - k, 3)
                Image(nsImage: icon).resizable().frame(width: 44, height: 44)
                    .offset(y: -20 * e)
                    .opacity(t < 1 ? 0.55 * (1 - k) : 0)
                    .allowsHitTesting(false)
            }
        }
    }

    /// An arrow nudging toward the list.
    private struct Bounce: View {
        var body: some View {
            TimelineView(.animation(paused: DragCard.still)) { tl in
                let t = tl.date.timeIntervalSinceReferenceDate
                Image(systemName: "arrow.up")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color(cgColor: Brand.violet.cgColor))
                    .offset(y: DragCard.still ? 0 : -3 * abs(sin(t * 2.6)))
            }
        }
    }
}

/// The app's icon as a drag source carrying the app bundle's file URL.
private struct DraggableAppIcon: NSViewRepresentable {
    func makeNSView(context: Context) -> DragSourceView { DragSourceView() }
    func updateNSView(_ view: DragSourceView, context: Context) {}
}

final class DragSourceView: NSView, NSDraggingSource {
    private let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)

    override func draw(_ dirtyRect: NSRect) { icon.draw(in: bounds) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        item.setDraggingFrame(bounds, contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }
}

extension DragToSettings {
    /// `--ui-demo dragcard`: the card for each permission, light and dark, offscreen.
    static func demo(_ out: URL) {
        for p in Permission.allCases {
            for (style, angle) in [("dragcard", 0.0), ("dragcard-side", 90.0)] {
                for dark in [false, true] {
                    let card = DragCard(permission: p, angle: angle)
                    let size = card.size
                    let v = NSHostingView(rootView: card.padding(20))
                    v.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    v.frame = NSRect(x: 0, y: 0, width: size.width + 40, height: size.height + 40)
                    let w = NSWindow(contentRect: v.frame, styleMask: .borderless, backing: .buffered, defer: false)
                    w.contentView = v
                    v.layoutSubtreeIfNeeded()
                    PolicyStyle.snapshot(v, to: out.appendingPathComponent("\(style)-\(p.rawValue)-\(dark ? "dark" : "light").png"))
                }
            }
        }
    }
}

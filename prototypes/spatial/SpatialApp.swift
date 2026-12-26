import AppKit
import CoreGraphics
import SwiftUI

struct WindowSnapshot {
    let targets: [TargetWindow]
    let surfaces: [WindowSurface]
    func uncovered(_ target: TargetWindow, region: CGRect? = nil) -> Bool {
        let global = region?.offsetBy(dx: target.frame.minX, dy: target.frame.minY) ?? target.frame
        return regionIsUncovered(targetID: target.id, globalRegion: global, surfaces: surfaces)
    }
}
@MainActor func snapshot() -> WindowSnapshot {
    let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let surfaces: [WindowSurface] = rows.compactMap { row in
        guard let id = row[kCGWindowNumber as String] as? UInt32,
              let pid = row[kCGWindowOwnerPID as String] as? Int32,
              pid != ProcessInfo.processInfo.processIdentifier,
              let layer = row[kCGWindowLayer as String] as? Int, layer >= 0,
              (row[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
              let raw = row[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: raw), !frame.isEmpty else { return nil }
        return WindowSurface(id: id, frame: frame)
    }
    let targets: [TargetWindow] = rows.compactMap { row in
        guard let id = row[kCGWindowNumber as String] as? UInt32,
              let pid = row[kCGWindowOwnerPID as String] as? Int32, pid != ProcessInfo.processInfo.processIdentifier,
              row[kCGWindowLayer as String] as? Int == 0,
              let raw = row[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: raw), frame.width >= 240, frame.height >= 160,
              let running = NSRunningApplication(processIdentifier: pid),
              running.activationPolicy == .regular,
              let bundle = running.bundleIdentifier, !bundle.lowercased().contains("securityagent"),
              !bundle.lowercased().contains("password"), !bundle.lowercased().contains("keychain"),
              !bundle.lowercased().contains("systempreferences") else { return nil }
        return TargetWindow(id: id, pid: pid, app: running.localizedName ?? "Application",
                            title: row[kCGWindowName as String] as? String ?? "", frame: frame)
    }
    return WindowSnapshot(targets: targets, surfaces: surfaces)
}
@MainActor func nsRect(_ r: CGRect) -> CGRect {
    let mainHeight = NSScreen.screens.first?.frame.height ?? 0
    return CGRect(x: r.minX, y: mainHeight-r.maxY, width: r.width, height: r.height)
}
@MainActor final class SelectorView: NSView {
    var start: CGPoint?
    var current: CGPoint?
    var onSelect: ((CGRect)->Void)?
    var onCancel: (() -> Void)?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) { start = convert(event.locationInWindow, from: nil); current = start; needsDisplay = true }
    override func mouseDragged(with event: NSEvent) { current = convert(event.locationInWindow, from: nil); needsDisplay = true }
    var selection: CGRect? {
        guard let a = start, let b = current else { return nil }
        return CGRect(x: min(a.x,b.x), y: min(a.y,b.y), width: abs(a.x-b.x), height: abs(a.y-b.y)).intersection(bounds)
    }
    override func mouseUp(with event: NSEvent) {
        current = convert(event.locationInWindow, from: nil)
        if let r = selection, r.width >= 16, r.height >= 16 { onSelect?(r) }
        else { start = nil; current = nil; needsDisplay = true }
    }
    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { onCancel?() } else { super.keyDown(with: event) } }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.22).setFill(); bounds.fill()
        if let rect = selection { NSColor.systemMint.withAlphaComponent(0.26).setFill(); rect.fill(); NSColor.systemMint.setStroke(); let p = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6); p.lineWidth = 3; p.stroke() }
        let msg = "Drag around the UI you want to delegate · Esc cancels"
        let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize: 14,weight:.semibold),.foregroundColor:NSColor.white]
        let sz = (msg as NSString).size(withAttributes: attrs)
        let badge = NSRect(x: 16,y:16,width: min(bounds.width - 32, sz.width+28),height:36)
        NSColor.black.withAlphaComponent(0.82).setFill(); NSBezierPath(roundedRect:badge,xRadius:10,yRadius:10).fill()
        (msg as NSString).draw(in:badge.insetBy(dx:14,dy:8),withAttributes:attrs)
    }
}
@MainActor final class SelectionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
@MainActor final class SpatialController: ObservableObject {
    @Published var windows: [TargetWindow] = []
    @Published var selected: UInt32?
    @Published var goal = ""
    @Published var model = SpatialSession()
    @Published var message = "Choose a visible window. No screenshots are captured."
    private var selector: NSPanel?
    private var marker: NSPanel?
    private var reviewWindow: NSWindow?
    private var timer: Timer?
    init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }
    func refresh() { windows = snapshot().targets; if !windows.contains(where:{$0.id == selected}) { selected = nil } }
    func tick() {
        guard let target = model.target else { return }
        let current = snapshot()
        let live = current.targets.first(where:{$0.id == target.id && $0.pid == target.pid})
        let before = model.phase
        let visible = current.uncovered(target, region: model.region)
        model.reconcile(live: live, frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier, regionVisible: visible)
        if model.phase == .stale {
            let wasSelecting = selector != nil
            selector?.orderOut(nil); selector = nil; marker?.orderOut(nil)
            // Return our review window without focusing another app or leaving
            // the selector stranded when a target becomes obscured mid-drag.
            if wasSelecting { reviewWindow?.orderFront(nil) }
            if before != .stale { message = "Window or selected region changed, moved, or became covered. Select it again." }
        }
        if model.phase == .done { marker?.orderOut(nil) }
        // Hide the mark whenever another real window covers the selected region.
        if let marker, model.region != nil, model.phase != .stale && model.phase != .done {
            if visible { marker.order(.above, relativeTo: Int(target.id)) } else { marker.orderOut(nil) }
        }
    }
    func begin() {
        let current = snapshot(); windows = current.targets
        guard let target = windows.first(where:{$0.id == selected}) else { message = "No visible eligible window."; return }
        guard current.uncovered(target) else {
            message = "The window is covered by another app. Bring its window into view yourself, then refresh."
            return
        }
        guard let own = NSApp.keyWindow ?? NSApp.windows.first(where:{$0.isVisible && !($0 is NSPanel)}) else { return }
        reviewWindow = own
        model.begin(target); goal = ""; selector?.orderOut(nil); marker?.orderOut(nil)
        own.orderOut(nil)
        let rect = nsRect(target.frame)
        guard NSScreen.screens.contains(where:{$0.frame.contains(rect)}) else {
            model.reset(); own.makeKeyAndOrderFront(nil); message = "Choose a window fully on one display."; return
        }
        let panel = SelectionPanel(contentRect: rect, styleMask: [.borderless,.nonactivatingPanel], backing: .buffered,defer:false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false; panel.level = .floating
        panel.isReleasedWhenClosed = false
        let view = SelectorView(frame:CGRect(origin:.zero,size:rect.size))
        view.onSelect = { [weak self] r in self?.selectedRegion(r) }
        view.onCancel = { [weak self] in self?.cancelSelection() }
        panel.contentView = view; selector = panel; panel.makeKeyAndOrderFront(nil); panel.makeFirstResponder(view)
    }
    func selectedRegion(_ region:CGRect) {
        guard let target = model.target else { return }
        let current = snapshot()
        guard current.targets.contains(target), current.uncovered(target, region: region) else {
            cancelSelection(); message = "The selected region changed or became covered. Select it again."; return
        }
        guard model.select(region) else { return }
        selector?.orderOut(nil); selector = nil; showMarker(target, region)
        reviewWindow?.setFrameTopLeftPoint(NSPoint(x: 30, y:(NSScreen.main?.visibleFrame.maxY ?? 800)-24))
        reviewWindow?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps:true)
        message = "Region captured as geometry only. Review the request before copying a handoff."
    }
    func showMarker(_ window: TargetWindow,_ region:CGRect) {
        marker?.orderOut(nil)
        let global = region.offsetBy(dx: window.frame.minX,dy: window.frame.minY)
        let panel = NSPanel(contentRect: nsRect(global),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.backgroundColor = .clear; panel.isOpaque = false; panel.hasShadow = false; panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: RoundedRectangle(cornerRadius:6).strokeBorder(.mint,lineWidth:3).background(.mint.opacity(0.09)))
        marker = panel; panel.order(.above,relativeTo:Int(window.id))
    }
    func cancelSelection() { selector?.orderOut(nil); selector = nil; model.reset(); reviewWindow?.makeKeyAndOrderFront(nil); message = "Selection canceled. Nothing was sent." }
    func approve() {
        tick()
        guard model.phase == .draft else { return }
        let current = snapshot()
        let live = current.targets.first(where:{$0.id == model.target?.id})
        let visible = model.target.map { current.uncovered($0, region: model.region) } ?? false
        if model.approve(goal:goal,live:live,frontmostPID:NSWorkspace.shared.frontmostApplication?.processIdentifier,regionVisible:visible) {
            message = "Intent approved locally. Copy the handoff into an existing agent; no background action has run."
        } else { message = "Enter a request and keep the target window unchanged." }
    }
    func copy() {
        tick()
        guard let d = model.handoff() else { message = "Handoff not available while paused or stale."; return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(d.handoff,forType:.string)
        message = "Copied to your clipboard. Paste into your agent. No action is executed automatically."
    }
    func reset() { selector?.orderOut(nil); selector = nil; marker?.orderOut(nil); marker = nil; model.reset(); goal = ""; message = "Cleared local task. No external action."; refresh() }
}
/// Honest geometry preview, not a screenshot of the selected app.
struct RegionMap: View {
    let target: TargetWindow
    let region: CGRect
    var body: some View {
        GeometryReader { geo in
            let scale = min((geo.size.width - 8) / target.frame.width, (geo.size.height - 8) / target.frame.height)
            let size = CGSize(width: target.frame.width * scale, height: target.frame.height * scale)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 5).fill(.secondary.opacity(0.12))
                RoundedRectangle(cornerRadius: 5).strokeBorder(.secondary.opacity(0.40))
                RoundedRectangle(cornerRadius: 2).fill(.mint.opacity(0.25))
                    .frame(width: region.width * scale, height: region.height * scale)
                    .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(.mint, lineWidth: 1.5))
                    .offset(x: region.minX * scale, y: region.minY * scale)
            }
            .frame(width: size.width, height: size.height)
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .frame(width: 112, height: 66)
        .accessibilityLabel("Selected region inside target window")
    }
}
struct ContentView: View {
    @ObservedObject var c: SpatialController
    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            HStack(alignment:.top) {
                Image(systemName:"cursorarrow.motionlines").font(.system(size:26,weight:.medium)).foregroundStyle(.mint)
                VStack(alignment:.leading,spacing:3) { Text("Spatial collaboration").font(.title2.bold()); Text("Other Mouse · local branch preview").foregroundStyle(.secondary) }
                Spacer()
                Button("Refresh",systemImage:"arrow.clockwise") { c.refresh() }.labelStyle(.iconOnly)
            }
            HStack(spacing:8) {
                Label("Select",systemImage:"selection.pin.in.out")
                Image(systemName:"chevron.right").foregroundStyle(.tertiary)
                Label("Review",systemImage:"eye")
                Image(systemName:"chevron.right").foregroundStyle(.tertiary)
                Label("Handoff",systemImage:"arrow.up.right")
            }.font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if c.model.phase == .idle || c.model.phase == .stale {
                VStack(alignment:.leading,spacing:10) {
                    Text("Choose the window").font(.headline)
                    Picker("Visible window",selection:$c.selected) {
                        Text("Select a window").tag(UInt32?.none)
                        ForEach(c.windows) { w in Text(w.title.isEmpty ? "\(w.app) · #\(w.id)" : w.label).tag(Optional(w.id)) }
                    }.labelsHidden()
                    Text("Open the exact window you want to work on, then draw a rectangle.").font(.callout).foregroundStyle(.secondary)
                    Button("Select region",systemImage:"viewfinder") { c.begin() }.buttonStyle(.borderedProminent).disabled(c.selected == nil)
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment:.leading,spacing:6) {
                        Text(c.model.target?.label ?? "Window").font(.headline).lineLimit(2)
                        if let r = c.model.region {
                            Text("\(Int(r.width)) × \(Int(r.height)) pt").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text("x \(Int(r.minX)), y \(Int(r.minY))").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 5) { Circle().fill(c.model.phase == .paused ? .orange : .mint).frame(width:8,height:8); Text(c.model.phase.rawValue).font(.callout.weight(.medium)) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if let target = c.model.target, let region = c.model.region {
                        VStack(spacing: 4) {
                            RegionMap(target: target, region: region)
                            Text("Region in window").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }.padding(12).frame(maxWidth:.infinity,alignment:.leading).background(.quaternary.opacity(0.45),in:RoundedRectangle(cornerRadius:10))
                if c.model.phase == .draft {
                    Text("What should the agent do?").font(.headline)
                    TextEditor(text:$c.goal).font(.body).scrollContentBackground(.hidden).padding(8).frame(height:88).background(.quaternary.opacity(0.4),in:RoundedRectangle(cornerRadius:8)).overlay(RoundedRectangle(cornerRadius:8).strokeBorder(.secondary.opacity(0.25)))
                    Button("Approve intent", systemImage:"checkmark") { c.approve() }.buttonStyle(.borderedProminent).disabled(c.goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                } else if let draft = c.model.draft {
                    Text("Approved request").font(.headline)
                    Text(draft.goal).font(.body).lineLimit(4).frame(maxWidth:.infinity,alignment:.leading)
                    if c.model.phase == .ready { Button("Copy handoff",systemImage:"doc.on.doc") { c.copy() }.buttonStyle(.borderedProminent) }
                    if c.model.phase == .handed { Button("Mark finished",systemImage:"checkmark.circle") { c.model.complete() } }
                    if c.model.phase == .paused { Label("Wait until you leave the target app",systemImage:"hand.raised.fill").font(.callout).foregroundStyle(.orange) }
                }
                Button("Clear task") { c.reset() }.buttonStyle(.plain).foregroundStyle(.secondary)
            }
            Spacer(minLength:4)
            Divider()
            Text(c.message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Text("Local selection and review · agent dispatch is manual").font(.caption2.monospaced()).foregroundStyle(.tertiary)
        }.padding(22).frame(width:440,height:540,alignment:.topLeading)
    }
}
@main struct SpatialApp: App {
    @StateObject private var c = SpatialController()
    var body: some Scene { WindowGroup("Spatial collaboration") { ContentView(c:c) }.windowResizability(.contentSize) }
}

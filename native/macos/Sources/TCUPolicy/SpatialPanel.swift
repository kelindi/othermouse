import AppKit
import CoreGraphics
import SwiftUI

struct SpatialWindowSnapshot {
    let targets: [TargetWindow]
    let surfaces: [WindowSurface]
    func uncovered(_ target: TargetWindow, region: CGRect? = nil) -> Bool {
        let global = region?.offsetBy(dx: target.frame.minX, dy: target.frame.minY) ?? target.frame
        return regionIsUncovered(targetID: target.id, globalRegion: global, surfaces: surfaces)
    }
}
@MainActor func spatialWindowSnapshot() -> SpatialWindowSnapshot {
    let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    let surfaces: [WindowSurface] = rows.compactMap { row in
        guard let id = row[kCGWindowNumber as String] as? UInt32,
              let pid = row[kCGWindowOwnerPID as String] as? Int32,
              pid != ProcessInfo.processInfo.processIdentifier,
              let layer = row[kCGWindowLayer as String] as? Int, layer >= 0,
              (row[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
              let raw = row[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: raw), !frame.isEmpty else { return nil }
        // Exact known full-display system compositor proxies are not real
        // opaque app windows. Actual notification cards, overlays and Dock
        // strips still participate in occlusion.
        if let owner = row[kCGWindowOwnerName as String] as? String,
           isSpatialDisplayProxy(owner:owner,layer:layer,frame:frame,displays:NSScreen.screens.map { nsRect($0.frame) }) { return nil }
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
    return SpatialWindowSnapshot(targets: targets, surfaces: surfaces)
}
@MainActor func nsRect(_ r: CGRect) -> CGRect {
    let mainHeight = NSScreen.screens.first?.frame.height ?? 0
    return CGRect(x: r.minX, y: mainHeight-r.maxY, width: r.width, height: r.height)
}
@MainActor final class SelectorView: NSView {
    var start: CGPoint?
    var current: CGPoint?
    var onSelect: ((CGRect)->Void)?
    var allowedRegions: [CGRect] = [] { didSet { needsDisplay = true } }
    var isDragging: Bool { start != nil }
    var pointMode = false
    var isRegionAllowed: ((CGRect)->Bool)?
    var errorMessage: String?
    var onCancel: (() -> Void)?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from:nil)
        guard allowedRegions.contains(where: {$0.contains(p)}) else {
            errorMessage = "Start inside an unobscured part of this window."; needsDisplay = true; return
        }
        errorMessage = nil; start = p; current = p; needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) { current = convert(event.locationInWindow, from: nil); needsDisplay = true }
    var selection: CGRect? {
        guard let a = start, let b = current else { return nil }
        return CGRect(x: min(a.x,b.x), y: min(a.y,b.y), width: abs(a.x-b.x), height: abs(a.y-b.y)).intersection(bounds)
    }
    override func mouseUp(with event: NSEvent) {
        current = convert(event.locationInWindow, from: nil)
        if pointMode, let p=start, let area=allowedRegions.first(where:{$0.contains(p)}) {
            let size=CGSize(width:min(32,area.width),height:min(32,area.height))
            let rect=CGRect(x:min(max(p.x-size.width/2,area.minX),area.maxX-size.width),y:min(max(p.y-size.height/2,area.minY),area.maxY-size.height),width:size.width,height:size.height)
            if isRegionAllowed?(rect) == true { onSelect?(rect) }
            else { errorMessage="Point is no longer visible. Try again."; start=nil; current=nil; needsDisplay=true }
            return
        }
        if let r = selection, r.width >= 16, r.height >= 16 {
            if isRegionAllowed?(r) == true { onSelect?(r) }
            else { errorMessage = "Keep the rectangle inside a visible part of the window."; start = nil; current = nil; needsDisplay = true }
        } else { start = nil; current = nil; needsDisplay = true }
    }
    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { onCancel?() } else { super.keyDown(with: event) } }
    override func draw(_ dirtyRect: NSRect) {
        // A minimally tinted backing makes the entire panel a reliable mouse
        // hit surface even in a transparent gap; only lit regions are valid.
        NSColor.black.withAlphaComponent(0.12).setFill(); bounds.fill()
        NSColor.systemCyan.withAlphaComponent(0.055).setFill(); for r in allowedRegions { r.fill() }
        if let rect = selection { NSColor.systemMint.withAlphaComponent(0.26).setFill(); rect.fill(); NSColor.systemMint.setStroke(); let p = NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6); p.lineWidth = 3; p.stroke() }
        let msg = errorMessage ?? (pointMode ? "Click to place a comment · Esc returns to interact" : "Draw a box · Esc returns to interact")
        let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize: 14,weight:.semibold),.foregroundColor:NSColor.white]
        let sz = (msg as NSString).size(withAttributes: attrs)
        let badge = NSRect(x: 16,y:16,width: min(bounds.width - 32, sz.width+28),height:36)
        NSColor.black.withAlphaComponent(0.82).setFill(); NSBezierPath(roundedRect:badge,xRadius:10,yRadius:10).fill()
        (msg as NSString).draw(in:badge.insetBy(dx:14,dy:8),withAttributes:attrs)
    }
}
struct OutlineCandidate {
    let target: TargetWindow
    let globalBounds: CGRect
    let localBounds: CGRect
    let localVisibleRegions: [CGRect]
    func hit(_ point: CGPoint) -> Bool { localVisibleRegions.contains { $0.contains(point) } }
}
@MainActor final class OutlineView: NSView {
    var candidates: [OutlineCandidate] = [] { didSet { needsDisplay = true } }
    var onChoose: ((OutlineCandidate) -> Void)?
    var onCancel: (() -> Void)?
    private var hoveredID: UInt32?
    private var pointer: CGPoint?
    private var stack: [OutlineCandidate] = []
    private var stackIndex = 0
    private var note: String?
    private var tracking: NSTrackingArea?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let next = NSTrackingArea(rect:.zero,options:[.activeAlways,.inVisibleRect,.mouseMoved,.mouseEnteredAndExited],owner:self,userInfo:nil)
        addTrackingArea(next); tracking = next
    }
    override func mouseMoved(with event: NSEvent) { updateHover(event) }
    override func mouseEntered(with event: NSEvent) { updateHover(event) }
    override func mouseExited(with event: NSEvent) { hoveredID = nil; pointer = nil; stack = []; stackIndex = 0; needsDisplay = true }
    private func updateHover(_ event:NSEvent) {
        let p = convert(event.locationInWindow,from:nil)
        pointer = p
        let next = candidates.filter { $0.localBounds.contains(p) }
        if next.map(\.target.id) != stack.map(\.target.id) {
            stack = next; stackIndex = next.firstIndex(where:{$0.hit(p)}) ?? 0
            note = nil
        } else if let active = hoveredID, let index = next.firstIndex(where:{$0.target.id == active}) {
            stackIndex = index
        }
        hoveredID = stack.indices.contains(stackIndex) ? stack[stackIndex].target.id : nil
        needsDisplay = true
    }
    private func chooseHovered() {
        guard stack.indices.contains(stackIndex) else { onCancel?(); return }
        let item = stack[stackIndex]
        onChoose?(item)
    }
    override func mouseDown(with event: NSEvent) {
        updateHover(event); chooseHovered()
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?() }
        else if event.keyCode == 48, !stack.isEmpty {
            let step = event.modifierFlags.contains(.shift) ? -1 : 1
            stackIndex = (stackIndex + step + stack.count) % stack.count
            hoveredID = stack[stackIndex].target.id; note = nil; needsDisplay = true
        } else if event.keyCode == 36 { chooseHovered() }
        else { super.keyDown(with:event) }
    }
    private func paint(_ item:OutlineCandidate, active:Bool) {
        let bounds = item.localBounds.insetBy(dx:2,dy:2)
        guard bounds.width >= 8,bounds.height >= 8 else { return }
        let path = NSBezierPath(roundedRect:bounds,xRadius:9,yRadius:9)
        if active {
            NSColor.systemCyan.withAlphaComponent(0.12).setFill()
            for r in item.localVisibleRegions { r.fill() }
        }
        NSGraphicsContext.saveGraphicsState()
        // Outline true window bounds, not the largest clear rectangle.
        // Hidden edges remain faint; the hovered target is unmistakable.
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let glow = NSShadow(); glow.shadowColor = NSColor.systemCyan.withAlphaComponent(active ? 0.95 : 0.45)
            glow.shadowBlurRadius = active ? 18 : 7; glow.shadowOffset = .zero; glow.set()
        }
        NSColor.systemCyan.withAlphaComponent(active ? 1 : 0.48).setStroke()
        path.lineWidth = active ? 4 : 2
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let visible = item.localVisibleRegions.max { $0.width*$0.height < $1.width*$1.height } ?? bounds
        let label = (active ? "\(item.target.app) · \(stackIndex+1)/\(max(1,stack.count))" + (item.localVisibleRegions.isEmpty ? " · covered" : "") : item.target.app) as NSString
        let attrs:[NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:active ? 13 : 11,weight:.semibold),.foregroundColor:active ? NSColor.black : NSColor.white]
        let width = min(visible.width-16,label.size(withAttributes:attrs).width+20)
        if width > 40 && visible.height > 33 {
            let badge = NSRect(x:visible.minX+8,y:visible.minY+8,width:width,height:25)
            (active ? NSColor.systemCyan : NSColor.black.withAlphaComponent(0.78)).setFill()
            NSBezierPath(roundedRect:badge,xRadius:6,yRadius:6).fill()
            label.draw(in:badge.insetBy(dx:8,dy:4),withAttributes:attrs)
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.10).setFill(); bounds.fill()
        for item in candidates.reversed() where item.target.id != hoveredID { paint(item,active:false) }
        if let active = candidates.first(where: {$0.target.id == hoveredID}) { paint(active,active:true) }
        let help = (note ?? "Hover · Tab cycles overlapping windows · Click to draw · Esc") as NSString
        let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:15,weight:.semibold),.foregroundColor:NSColor.white]
        let sz = help.size(withAttributes:attrs)
        let badge = NSRect(x:max(12,(bounds.width-sz.width-34)/2),y:16,width:sz.width+34,height:36)
        NSColor.black.withAlphaComponent(0.9).setFill()
        NSBezierPath(roundedRect:badge,xRadius:13,yRadius:13).fill()
        help.draw(in:badge.insetBy(dx:17,dy:9),withAttributes:attrs)
    }
}

/// Noninteractive focus veil; preserves the real desktop and window order.
/// Only unobscured target regions remain undimmed, without capturing pixels.
@MainActor final class FocusMaskView: NSView {
    var holes: [CGRect] = [] { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect:bounds)
        path.windingRule = .evenOdd
        for hole in holes { path.appendRect(hole) }
        NSColor.black.withAlphaComponent(0.56).setFill(); path.fill()
    }
}

@MainActor final class SelectionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
enum SpatialFocusTool:String,CaseIterable { case interact="Interact", box="Draw box", point="Point comment" }

@MainActor final class SpatialController: ObservableObject {
    @Published var windows: [TargetWindow] = []
    @Published var selected: UInt32?
    @Published var goal = ""
    @Published var conversation = ""
    var contextReady:Bool { model.target?.isMessages != true || SpatialDraft.cleanConversation(conversation) != nil }
    @Published var focusTool:SpatialFocusTool = .interact
    @Published var focusedTarget:TargetWindow?
    @Published var anchorCandidate:SpatialElementAnchor?
    private var toolbar:NSPanel?
    var isFocusing:Bool { focusedTarget != nil }
    var composerSize:CGSize { CGSize(width:376,height:(isFocusing ? 184 : 278) + (model.target?.isMessages == true ? 51 : 0)) }
    func enterFocus(_ target:TargetWindow) {
        focusedTarget=target; focusTool = .interact
        SpatialReviewBoard.shared.selectWindow(target)
        selected=target.id; model.begin(target)
        selectorRegion=nil
        reviewWindow?.orderOut(nil)
        updateFocus(target,snapshot:spatialWindowSnapshot())
        showToolbar(target)
    }
    private func showToolbar(_ target:TargetWindow) {
        let p:NSPanel
        if let toolbar { p=toolbar }
        else {
            p=SelectionPanel(contentRect:CGRect(x:0,y:0,width:506,height:52),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
            p.isOpaque=false; p.backgroundColor = .clear; p.level = .floating; p.hasShadow=true; p.isReleasedWhenClosed=false
            let host=NSHostingView(rootView:SpatialFocusToolbar(c:self).frame(width:506,height:52).clipShape(RoundedRectangle(cornerRadius:13)))
            host.sizingOptions=[]; p.contentView=host; p.setContentSize(CGSize(width:506,height:52))
            toolbar=p
        }
        let rect=nsRect(target.frame)
        if let screen=NSScreen.screens.first(where:{$0.frame.intersects(rect)}) {
            let bounds=screen.visibleFrame
            let width=min(CGFloat(506),bounds.width)
            let x=min(max(rect.midX-width/2,bounds.minX),bounds.maxX-width)
            let y=max(bounds.minY+8, min(rect.minY-60,bounds.maxY-60))
            let location=CGRect(x:x,y:y,width:width,height:52)
            if p.frame != location { p.setFrame(location,display:true) }
        }
        p.orderFrontRegardless()
    }
    func chooseTool(_ new:SpatialFocusTool) {
        guard let target=focusedTarget else { return }
        if new == .interact || new == focusTool {
            returnToInteract(); return
        }
        selector?.orderOut(nil); selector=nil; selectorRegion=nil
        reviewWindow?.orderOut(nil); marker?.orderOut(nil)
        focusTool=new
        let current=spatialWindowSnapshot()
        guard let live=current.targets.first(where:{$0.id==target.id&&$0.pid==target.pid}) else { endFocus(); return }
        focusedTarget=live
        let screen=NSScreen.screens.first(where:{nsRect($0.frame).intersects(live.frame)})
        let area=screen.map{live.frame.intersection(nsRect($0.frame))} ?? live.frame
        selected=live.id
        if !begin(forcedArea:area) { returnToInteract(); return }
        toolbar?.orderFrontRegardless()
    }
    func returnToInteract() {
        selector?.orderOut(nil); selector=nil; selectorRegion=nil
        marker?.orderOut(nil); marker=nil; reviewWindow?.orderOut(nil)
        goal=""; conversation=""; anchorCandidate=nil; focusTool = .interact
        if let target=focusedTarget {
            let current=spatialWindowSnapshot()
            if let live=current.targets.first(where:{$0.id==target.id && $0.pid==target.pid}) {
                focusedTarget=live; model.begin(live); updateFocus(live,snapshot:current); showToolbar(live)
            } else { endFocus() }
        }
    }
    func endFocus() {
        toolbar?.orderOut(nil); toolbar=nil; focusedTarget=nil; focusTool = .interact
        selector?.orderOut(nil); selector=nil; selectorRegion=nil
        marker?.orderOut(nil); marker=nil; clearFocus()
        reviewWindow?.orderOut(nil); model.reset()
    }
    @Published var selectionAvailable = true
    @Published var recipients: [SpatialRecipient] = []
    @Published var selectedRecipient: SpatialRecipient?
    @Published var selectedHarness: Harness?
    @Published var agentStates: [Harness:AgentStatus] = [:]
    private var recipientHarness: [SpatialRecipient:Harness] = [:]
    private var lastCatalogRefresh = Date.distantPast
    var destinationRows: [Harness] {
        Harness.rows(agentStates).filter { directCLIs.contains($0) || !destinations(for:$0).isEmpty }
    }
    @Published var choosingSession: Harness?
    @Published var launchPending = false
    @Published var dotAvailable = false
    private var directCLIs:Set<Harness> = []
    private var appDestinations:[Harness:URL] = [:]
    func handoffVerb(_ h:Harness) -> String {
        if directCLIs.contains(h) { return "New task" }
        if !destinations(for:h).isEmpty { return "Queue to session" }
        if appDestinations[h] != nil { return "Copy & open" }
        return "Copy"
    }
    func addComment() {
        if model.phase == .draft { approve() }
        tick()
        guard model.canHandoff, let draft=model.draft else { message="Selection changed. Try again."; return }
        let anchor = focusTool == .point ? anchorCandidate : nil
        guard SpatialReviewBoard.shared.add(draft,anchor:anchor) else { message="Keep comments under 1,200 characters and up to 20 notes."; return }
        _=model.handoff()
        if isFocusing { if let n=SpatialReviewBoard.shared.model.notes.last { SpatialReviewBoard.shared.selectPage(SpatialReviewPage.key(n)) }; returnToInteract() }
        else { clearFocus(); marker?.orderOut(nil); reviewWindow?.close() }
    }
    func showComments() {
        reviewWindow?.close()
        SpatialReviewBoard.shared.present()
    }
    func sendToDot() {
        if model.phase == .draft { approve() }
        tick()
        guard model.canHandoff,let draft=model.draft else { message="Selection changed. Try again."; return }
        launchPending=true
        SpatialDotRoute.shared.send(prompt:draft.handoff,id:draft.revision) { [weak self] result in
            guard let self else { return }; self.launchPending=false
            switch result {
            case .submitted:
                SpatialReviewBoard.shared.record(id:draft.revision,destination:"Dot · iMessage",prompt:draft.handoff,status:.submitted)
                _=self.model.handoff(); self.clearFocus(); self.marker?.orderOut(nil); self.reviewWindow?.close()
            case .unconfirmed:
                SpatialReviewBoard.shared.record(id:draft.revision,destination:"Dot · iMessage",prompt:draft.handoff,status:.unconfirmed)
                self.message="Could not confirm the Dot message. Check Messages or Automation permission before retrying."
            case .tooLong: self.message="Dot message is too long. Choose a shorter request."
            case .unavailable: self.message="Dot is unavailable or already sending. Your request stays here."
            }
        }
    }
    func useAgent(_ harness:Harness) {
        guard !launchPending && !goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return }
        let sessions = destinations(for:harness)
        if directCLIs.contains(harness) {
            if !sessions.isEmpty { choosingSession = harness; return }
            openTask(harness); return
        }
        if sessions.count > 1 { choosingSession = harness; return }
        if let r = sessions.first { selectDestination(harness,recipient:r); sendToAgent(); return }
        selectDestination(harness); copyAndOpen(harness)
    }
    func openTask(_ h:Harness) {
        if model.phase == .draft { approve() }
        tick()
        guard model.canHandoff, let draft = model.draft else { message = "Selection changed. Try again."; return }
        launchPending = true
        SpatialLaunch.open(draft,in:h) { [weak self] accepted in
            guard let self else { return }
            self.launchPending = false
            if accepted {
                _ = self.model.handoff()
                SpatialReviewBoard.shared.record(id:draft.revision,destination:h.title,prompt:draft.handoff,status:.opened)
                self.clearFocus(); self.marker?.orderOut(nil)
                self.message = "Opened " + h.title + " with the initial request. Its normal approvals still apply."
                self.reviewWindow?.close()
            } else {
                SpatialReviewBoard.shared.record(id:draft.revision,destination:h.title,prompt:draft.handoff,status:.failed)
                self.message = "Could not open " + h.title + ". Your request is still here; try again or copy."
            }
        }
    }
    func copyAndOpen(_ h:Harness? = nil) {
        if model.phase == .draft { approve() }
        tick()
        guard let draft = model.handoff() else { message = "The selection changed. Try again."; return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(draft.handoff,forType:.string)
        SpatialReviewBoard.shared.record(id:draft.revision,destination:h?.title ?? "Clipboard",prompt:draft.handoff,status:.copied)
        let app = h.flatMap { appDestinations[$0] }
        clearFocus(); marker?.orderOut(nil); reviewWindow?.close()
        if let app {
            let configuration = NSWorkspace.OpenConfiguration(); configuration.activates = true
            NSWorkspace.shared.openApplication(at:app,configuration:configuration) { _,_ in }
        }
    }
    func destinations(for harness:Harness) -> [SpatialRecipient] { recipients.filter { recipientHarness[$0] == harness } }
    func selectDestination(_ harness:Harness?, recipient:SpatialRecipient? = nil) {
        selectedHarness = harness; selectedRecipient = recipient
    }
    var destinationTitle: String {
        if let r = selectedRecipient { return recipientName(r) }
        if let h = selectedHarness { return h.title + " · copy" }
        return "Copy to clipboard"
    }
    func destinationStatus(_ h:Harness) -> String {
        if !destinations(for:h).isEmpty { return "Ready to queue" }
        if h == .other { return "Manual handoff" }
        switch agentStates[h] ?? .notInstalled {
        case .added: return "Added · not ready"
        case .available,.adding: return "Setup needed"
        case .notInstalled: return "Not installed"
        }
    }
    @Published var sentTo: String?
    private var recipientNames: [SpatialRecipient:String] = [:]
    private var submittedRevision: UUID?
    private var deliveryStatus: SpatialInbox.DeliveryStatus?
    @Published var model = SpatialSession()
    @Published var message = "Choose the app window you want to give a task."
    private var selector: NSPanel?
    private var selectorRegion: CGRect? // target-relative allowed selection surface
    private var marker: NSPanel?
    private var focusPanels: [NSPanel] = []
    private func clearFocus() {
        for p in focusPanels { p.orderOut(nil) }; focusPanels = []
    }
    private func updateFocus(_ target: TargetWindow, snapshot: SpatialWindowSnapshot) {
        let regions = uncoveredRegions(targetID:target.id,surfaces:snapshot.surfaces)
        if focusPanels.isEmpty {
            for screen in NSScreen.screens {
                let p = NSPanel(contentRect:screen.frame,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
                p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
                p.level = .floating; p.ignoresMouseEvents = true; p.isReleasedWhenClosed = false
                p.collectionBehavior = [.fullScreenAuxiliary]
                p.contentView = FocusMaskView(frame:CGRect(origin:.zero,size:screen.frame.size))
                focusPanels.append(p); p.orderFrontRegardless()
            }
        }
        for p in focusPanels {
            let screen = nsRect(p.frame)
            (p.contentView as? FocusMaskView)?.holes = regions.map { $0.intersection(screen) }
                .filter { !$0.isNull && !$0.isEmpty }
                .map { $0.offsetBy(dx:-screen.minX,dy:-screen.minY) }
        }
    }
    weak var reviewWindow: NSWindow?
    private var timer: Timer?
    init(audit:Bool = false) {
        guard !audit else {return}
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }
    func refresh() {
        windows = spatialWindowSnapshot().targets
        if !windows.contains(where:{$0.id == selected}) { selected = nil }
        refreshRecipients()
    }
    func refreshRecipients() {
        if Date().timeIntervalSince(lastCatalogRefresh) > 8 {
            lastCatalogRefresh = Date()
            SpatialDotRoute.shared.refresh(); dotAvailable=SpatialLocalDot.available
            agentStates = Harness.detectedStates(home:FileManager.default.homeDirectoryForCurrentUser)
            directCLIs = Set(Harness.allCases.filter { $0.spatialCLI() != nil })
            appDestinations = Dictionary(uniqueKeysWithValues:Harness.allCases.compactMap { h in h.spatialApplicationURL().map { (h,$0) } })
        }
        guard ProcessInfo.processInfo.environment["TCU_SPATIAL_HANDOFF"] == "1" else {
            if !recipients.isEmpty { recipients = [] }; selectedRecipient = nil; return
        }
        let ready = SpatialInboxCoordinator.shared.readyRecipients()
        var names: [SpatialRecipient:String] = [:]
        var harnesses: [SpatialRecipient:Harness] = [:]
        for session in PolicyEngine.shared.activeSessions {
            let r = SpatialRecipient(pid:session.senderPID,conversation:session.conversation)
            guard ready.contains(r) else { continue }
            let h = recipientHarness[r] ?? Harness.spatialHost(pid:session.senderPID)
            harnesses[r] = h
            let host = h == .other ? AgentHosts.apps(of:session.senderPID).first?.name ?? "Agent" : h.title
            names[r] = "\(host) · \(session.app.displayName) · \(r.conversation.suffix(6))"
        }
        recipientHarness = harnesses; recipientNames = names
        let next = names.keys.sorted { $0.id < $1.id }
        if next != recipients { recipients = next }
        if let selectedRecipient, !recipients.contains(selectedRecipient) {
            // Preserve the intended agent, never silently choose another session.
            self.selectedRecipient = nil
            message = "That session disconnected. Your request is still here; choose a session or copy."
        }
    }
    func recipientName(_ recipient: SpatialRecipient) -> String { recipientNames[recipient] ?? "Agent" }
    func sendToAgent() {
        if model.phase == .draft { approve() }
        tick()
        refreshRecipients()
        guard model.canHandoff, let recipient = selectedRecipient, recipients.contains(recipient),
              let draft = model.draft else { message = "Choose a connected agent while the target is available."; return }
        // The explicit Send click authorizes this text-only handoff to this exact destination.
        guard SpatialInboxCoordinator.shared.submit(draft, to:recipient), model.handoff() != nil else {
            message = "This agent already has a pending request or disconnected."; return
        }
        submittedRevision = draft.revision
        deliveryStatus = .queued
        sentTo = recipientName(recipient)
        SpatialReviewBoard.shared.record(id:draft.revision,destination:sentTo ?? "Agent",prompt:draft.handoff,status:.queued)
        clearFocus(); marker?.orderOut(nil)
        message = "Queued for " + (sentTo ?? "agent") + ". Agent retrieves on request; execution not confirmed."
    }
    func tick() {
        guard let target = model.target else { return }
        let current = spatialWindowSnapshot()
        let live = current.targets.first(where:{$0.id == target.id && $0.pid == target.pid})
        // During normal interaction, window movement is allowed. Retarget
        // geometry only before drawing, never silently move a saved region.
        if isFocusing && focusTool == .interact && model.phase == .selecting && selector == nil {
            guard let live else { endFocus(); return }
            if !target.matchesGeometry(live) { focusedTarget=live; model.begin(live) }
            updateFocus(live,snapshot:current); showToolbar(live); return
        }
        if let revision = submittedRevision {
            let next = SpatialInboxCoordinator.shared.status(revision:revision)
            if next != deliveryStatus {
                deliveryStatus = next
                if next == .claimed { SpatialReviewBoard.shared.updateReceipt(id:revision,status:.retrieved); message = "Delivered to " + (sentTo ?? "the agent") + ". Execution not confirmed." }
                if next == .unavailable { SpatialReviewBoard.shared.updateReceipt(id:revision,status:.expired); message = "The request expired or became unavailable. Select and approve again." }
            }
        }
        let before = model.phase
        refreshRecipients()
        var visible = current.uncovered(target, region: model.region ?? selectorRegion)
        if model.phase == .selecting, let relativeBounds = selectorRegion {
            let global = relativeBounds.offsetBy(dx:target.frame.minX,dy:target.frame.minY)
            let regions = uncoveredRegions(targetID:target.id,surfaces:current.surfaces).map { $0.intersection(global) }.filter { !$0.isNull && $0.width >= 16 && $0.height >= 16 }
            visible = !regions.isEmpty
            if let view = selector?.contentView as? SelectorView {
                view.allowedRegions = regions.map { $0.offsetBy(dx:-global.minX,dy:-global.minY) }
                view.needsDisplay = true
            }
        }
        if selectionAvailable != visible { selectionAvailable = visible }
        // Transient hover menus or another window crossing the selection must
        // not destroy an unapproved draft. Approval/claim still fail closed.
        let unapproved = model.phase == .draft || model.phase == .selecting || model.canHandoff
        model.reconcile(live: live, frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier, regionVisible: unapproved || visible)
        if model.phase == .stale {
            clearFocus()
            if let revision = submittedRevision, deliveryStatus == .queued { SpatialInboxCoordinator.shared.cancel(revision:revision); submittedRevision = nil }
            let wasSelecting = selector != nil
            selector?.orderOut(nil); selector = nil; marker?.orderOut(nil)
            // Return our review window without focusing another app or leaving
            // the selector stranded when a target becomes obscured mid-drag.
            if wasSelecting { reviewWindow?.orderFront(nil) }
            if before != .stale {
                if live == nil { message = "The selected window closed or is no longer visible. Choose again." }
                else if live?.frame != target.frame { message = "The window moved or resized. Choose it again." }
                else { message = "The selected region is now covered. Choose again." }
            }
        }
        let controlsVisible = model.phase == .selecting || model.phase == .draft || model.canHandoff
        if !controlsVisible { marker?.orderOut(nil); clearFocus() }
        else if model.phase != .stale { updateFocus(target,snapshot:current) }
        // Hide the mark whenever another real window covers the selected region.
        if let marker, model.region != nil, controlsVisible {
            if visible { marker.orderFrontRegardless(); reviewWindow?.orderFrontRegardless() } else { marker.orderOut(nil) }
        }
    }
    var isSelecting: Bool { selector != nil }
    @discardableResult func begin(forcedArea: CGRect? = nil) -> Bool {
        let current = spatialWindowSnapshot(); windows = current.targets
        guard let target = windows.first(where:{$0.id == selected}) else { message = "No visible eligible window."; return false }
        guard let available = forcedArea ?? largestUncoveredRegion(targetID: target.id, surfaces: current.surfaces),
              target.frame.contains(available) else {
            message = "No visible area large enough to select. Move the window into view, then refresh."
            return false
        }
        guard let own = reviewWindow ?? NSApp.keyWindow else { return false }
        reviewWindow = own
        if let revision = submittedRevision { SpatialInboxCoordinator.shared.cancel(revision:revision); submittedRevision = nil; sentTo = nil }
        model.begin(target); goal = ""; selector?.orderOut(nil); marker?.orderOut(nil)
        selectorRegion = available.offsetBy(dx:-target.frame.minX,dy:-target.frame.minY)
        own.orderOut(nil)
        let rect = nsRect(available)
        guard NSScreen.screens.contains(where:{$0.frame.contains(rect)}) else {
            model.reset(); own.makeKeyAndOrderFront(nil); message = "Choose a window fully on one display."; return false
        }
        let panel = SelectionPanel(contentRect: rect, styleMask: [.borderless,.nonactivatingPanel], backing: .buffered,defer:false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false; panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = false; panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.fullScreenAuxiliary]
        let view = SelectorView(frame:CGRect(origin:.zero,size:rect.size))
        view.allowedRegions = uncoveredRegions(targetID:target.id,surfaces:current.surfaces)
            .map { $0.intersection(available) }.filter { !$0.isNull && $0.width >= 16 && $0.height >= 16 }
            .map { $0.offsetBy(dx:-available.minX,dy:-available.minY) }
        guard !view.allowedRegions.isEmpty else { model.reset(); own.orderFrontRegardless(); message = "No visible area available."; return false }
        view.isRegionAllowed = { region in
            let fresh = spatialWindowSnapshot()
            return fresh.targets.contains(where:{$0.matchesGeometry(target)}) && fresh.uncovered(target,region:region.offsetBy(dx:available.minX-target.frame.minX,dy:available.minY-target.frame.minY))
        }
        view.onSelect = { [weak self] r in self?.selectedRegion(r) }
        view.pointMode = focusTool == .point
        view.onCancel = { [weak self] in
            guard let self else { return }
            if self.isFocusing { self.returnToInteract() } else { self.cancelSelection() }
        }
        updateFocus(target,snapshot:current)
        panel.contentView = view; selector = panel; panel.orderFrontRegardless(); panel.makeKeyAndOrderFront(nil); panel.makeFirstResponder(view)
        return true
    }
    func selectedRegion(_ region:CGRect) {
        guard let target = model.target, let allowed = selectorRegion else { return }
        let relative = region.offsetBy(dx:allowed.minX,dy:allowed.minY)
        let current = spatialWindowSnapshot()
        guard allowed.contains(relative), current.targets.contains(where:{$0.matchesGeometry(target)}), current.uncovered(target, region: relative) else {
            if let view = selector?.contentView as? SelectorView {
                view.errorMessage = "Window changed during the drag. Draw again in a visible area."; view.start = nil; view.current = nil; view.needsDisplay = true
            }; return
        }
        guard model.select(relative) else { return }
        let currentTitle = current.targets.first(where:{$0.matchesGeometry(target)})?.title ?? ""
        conversation = target.isMessages ? (SpatialAnchorReader.conversationTitle(in:target) ?? (currentTitle == "Messages" ? "" : currentTitle)) : ""
        anchorCandidate = focusTool == .point ? SpatialAnchorReader.capture(SpatialDraft(target:target,region:relative,goal:"",revision:UUID())) : nil
        selector?.orderOut(nil); selector = nil; selectorRegion = nil; showMarker(target, relative)
        let global = nsRect(relative.offsetBy(dx:target.frame.minX,dy:target.frame.minY))
        if let w = reviewWindow, let screen = NSScreen.screens.first(where: { $0.frame.intersects(global) }) {
            w.setFrame(spatialComposerFrame(region:global,size:composerSize,visibleFrame:screen.visibleFrame),display:true)
        }
        reviewWindow?.makeKeyAndOrderFront(nil); reviewWindow?.orderFrontRegardless()
        message = "Describe what you want changed."
    }
    func showMarker(_ window: TargetWindow,_ region:CGRect) {
        marker?.orderOut(nil)
        let global = region.offsetBy(dx: window.frame.minX,dy: window.frame.minY)
        let panel = NSPanel(contentRect: nsRect(global),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.backgroundColor = .clear; panel.isOpaque = false; panel.hasShadow = false; panel.ignoresMouseEvents = true
        panel.contentView = NSHostingView(rootView: RoundedRectangle(cornerRadius:6).strokeBorder(.mint,lineWidth:3).background(.mint.opacity(0.09)))
        panel.level = .floating; marker = panel; panel.orderFrontRegardless()
    }
    func cancelSelection(showReview: Bool = false) { clearFocus(); selector?.orderOut(nil); selector = nil; selectorRegion = nil; model.reset(); if showReview { reviewWindow?.makeKeyAndOrderFront(nil) }; message = "Selection canceled. Nothing was sent." }
    func approve() {
        tick()
        guard model.phase == .draft else { return }
        let current = spatialWindowSnapshot()
        let live = current.targets.first(where:{$0.id == model.target?.id})
        // The rectangle was validated against visible pixels when it was drawn.
        // A subsequent covering window is not an obstacle to sending TEXT.
        // The window identity and geometry remain mandatory; retrieval and all
        // native action authorization still require fresh observation.
        if model.approve(goal:goal,live:live,frontmostPID:NSWorkspace.shared.frontmostApplication?.processIdentifier,regionVisible:true,conversation:conversation) {
            refreshRecipients()
            message = "Intent approved locally. Choose a connected agent or copy the request; no background action has run."
        } else { message = contextReady ? "Enter a request and keep the target window unchanged." : "Confirm the Messages conversation first." }
    }
    func copy() {
        if model.phase == .draft { approve() }
        tick()
        guard let d = model.handoff() else { message = "Handoff not available while paused or stale."; return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(d.handoff,forType:.string)
        message = "Copied to your clipboard. Paste into your agent. No action is executed automatically."
    }
    func close() {
        timer?.invalidate(); timer = nil
        endFocus()
        // An explicit Send survives closing the review panel until its short
        // expiry; Clear (below) is the explicit revoke action.
        submittedRevision = nil
        reset()
    }
    func reset() { clearFocus(); if let revision = submittedRevision { SpatialInboxCoordinator.shared.cancel(revision:revision) }; submittedRevision = nil; sentTo = nil; selector?.orderOut(nil); selector = nil; selectorRegion = nil; marker?.orderOut(nil); marker = nil; model.reset(); goal = ""; message = "Cleared local task. No external action."; refresh() }
}
struct SpatialFocusToolbar:View {
    @ObservedObject var c:SpatialController
    @ObservedObject var board=SpatialReviewBoard.shared
    @State private var destinations=false
    var body:some View {
        HStack(spacing:7) {
            tool(.interact,"cursorarrow")
            tool(.box,"rectangle.dashed")
            tool(.point,"bubble.left")
            Divider().frame(height:22)
            Button { board.selectWindow(c.focusedTarget);board.present() } label: { Label("\(board.pendingCount)",systemImage:"bubble.left.and.bubble.right").font(.caption.weight(.medium)) }
                .buttonStyle(.borderless).help("Review numbered comments")
            Spacer(minLength:0)
            Button { board.selectWindow(c.focusedTarget);destinations.toggle() } label: { Label("Send",systemImage:"paperplane").font(.caption.weight(.semibold)) }
                .buttonStyle(.borderedProminent).disabled(board.readyCount==0 || board.launching)
                .popover(isPresented:$destinations,arrowEdge:.top) {
                    SpatialSendActions(board:board,onChoose:{destinations=false}).padding(14).frame(width:300)
                }
            Button("Exit focus",systemImage:"xmark") { c.endFocus(); c.reviewWindow?.close() }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Exit focus")
        }.padding(.horizontal,11).padding(.vertical,8).frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(PolicyStyle.paper).font(PolicyStyle.text(12)).foregroundStyle(PolicyStyle.ink)
    }
    private func tool(_ tool:SpatialFocusTool,_ icon:String)->some View {
        Button { c.chooseTool(tool) } label: {
            Label(tool.rawValue,systemImage:icon).font(.caption.weight(.medium))
                .padding(.horizontal,4).padding(.vertical,3)
                .background(c.focusTool==tool ? Color.accentColor.opacity(0.17) : Color.clear,in:RoundedRectangle(cornerRadius:6))
        }.buttonStyle(.borderless).help(tool.rawValue).accessibilityAddTraits(c.focusTool==tool ? .isSelected : [])
    }
}

/// Compact in-context request composer; the real highlighted region remains
/// visible beside it. No duplicate window picker or abstract geometry map.
struct SpatialContentView: View {
    @ObservedObject var c: SpatialController
    var board=SpatialReviewBoard.shared
    @FocusState private var inputFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:8) {
                PolicyStyle.mark(nil,side:19,onDark:colorScheme == .dark)
                Text(c.model.target?.app ?? "Other Mouse").font(.headline).lineLimit(1)
                if let r = c.model.region {
                    Text("\(Int(r.width)) × \(Int(r.height))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength:4)
                if board.pendingCount > 0 {
                    Button("\(board.pendingCount) " + (board.pendingCount == 1 ? "comment" : "comments"),systemImage:"bubble.left") { c.showComments() }.buttonStyle(.borderless).font(.caption)
                }
                Button("Close",systemImage:"xmark") { if c.isFocusing { c.returnToInteract() } else { c.reviewWindow?.close() } }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).keyboardShortcut(.cancelAction)
            }
            if c.model.phase == .draft || c.model.canHandoff {
                if c.model.target?.isMessages == true {
                    VStack(alignment:.leading,spacing:3) {
                        Text("Conversation").font(.caption.weight(.medium))
                        TextField("Confirm conversation name",text:$c.conversation).textFieldStyle(.roundedBorder)
                            .disabled(c.model.phase != .draft)
                    }
                }
                ZStack(alignment:.topLeading) {
                    if c.goal.isEmpty { Text("What should change here?").foregroundStyle(.secondary).padding(.horizontal,8).padding(.vertical,10).allowsHitTesting(false) }
                    TextEditor(text:$c.goal).font(.body).scrollContentBackground(.hidden)
                        .padding(4).frame(height:88).focused($inputFocused)
                        .disabled(c.model.phase != .draft)
                }.background(.quaternary,in:RoundedRectangle(cornerRadius:8))
                if c.isFocusing {
                    HStack {
                        Label(c.anchorCandidate == nil ? "Region" : "Element linked",systemImage:c.anchorCandidate == nil ? "rectangle.dashed" : "scope").font(.caption).foregroundStyle(PolicyStyle.soft)
                        Spacer(minLength:4)
                        Button("Cancel") { c.returnToInteract() }.buttonStyle(.borderless)
                        Button("Add comment",systemImage:"plus.message") { c.addComment() }
                            .buttonStyle(.borderedProminent).disabled(!c.contextReady || c.goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    }
                } else {
                HStack {
                    Text(c.choosingSession == nil ? "Send request" : "Choose a session").font(.caption.weight(.semibold))
                    Spacer(minLength:4)
                    Button("Add comment",systemImage:"plus.message") { c.addComment() }
                        .buttonStyle(.bordered).disabled(!c.contextReady || c.launchPending || c.goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    Button("Copy",systemImage:"doc.on.doc") { c.copyAndOpen() }
                        .buttonStyle(.borderless).disabled(!c.contextReady || c.goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                }
                if let h = c.choosingSession {
                    Button("Back to agents",systemImage:"chevron.left") { c.choosingSession = nil }.buttonStyle(.plain).font(.caption)
                    ScrollView {
                        VStack(alignment:.leading,spacing:5) {
                            ForEach(c.destinations(for:h)) { r in
                                Button(c.recipientName(r) + " · Queue") {
                                    c.selectDestination(h,recipient:r); c.sendToAgent()
                                }.buttonStyle(.bordered)
                            }
                            if c.handoffVerb(h) == "New task" { Button("New " + h.title + " task") { c.openTask(h) }.buttonStyle(.borderedProminent) }
                        }
                    }.frame(maxHeight:145)
                } else {
                    if c.destinationRows.isEmpty && !c.dotAvailable { Text("No available agents. Add or reconnect an agent in Settings, or Copy instead.").font(.caption).foregroundStyle(.secondary) }
                    ScrollView {
                        LazyVGrid(columns:[GridItem(.flexible(),spacing:6),GridItem(.flexible(),spacing:6)],spacing:6) {
                            if c.dotAvailable {
                                Button {
                                    if c.model.phase == .draft { c.approve() }
                                    if c.model.canHandoff,let d=c.model.draft,SpatialLocalDot.queue(prompt:d.handoff,id:d.revision) {
                                        SpatialReviewBoard.shared.record(id:d.revision,destination:"Dot · ChatGPT",prompt:d.handoff,status:.localQueued)
                                        _=c.model.handoff(); c.endFocus(); c.reviewWindow?.close(); SpatialLocalDot.openApp()
                                    } else { c.message="Dot local inbox unavailable. Request retained." }
                                } label: {
                                    HStack(spacing:7) {
                                        Image(systemName:"message.fill").foregroundStyle(.green).frame(width:19,height:19)
                                        VStack(alignment:.leading,spacing:2) {
                                            Text("Dot").font(.caption.weight(.medium))
                                            Text("Queue in ChatGPT").font(.caption2).foregroundStyle(.secondary)
                                        }; Spacer(minLength:0)
                                    }.padding(.vertical,3).frame(maxWidth:.infinity,alignment:.leading)
                                }.buttonStyle(.bordered)
                                    .disabled(!c.contextReady || c.launchPending || c.goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                                    .help("Opens ChatGPT and queues the request for a check about every 5 minutes, not instant delivery.")
                            }
                            ForEach(c.destinationRows) { h in
                                Button { c.useAgent(h) } label: {
                                    HStack(spacing:7) {
                                        if let icon = h.logo() {
                                            Image(nsImage:icon).resizable().scaledToFit().frame(width:19,height:19)
                                        } else { Image(systemName:"person.crop.circle").frame(width:19,height:19) }
                                        VStack(alignment:.leading,spacing:2) {
                                            Text(h.title).font(.caption.weight(.medium)).lineLimit(1)
                                            Text(c.handoffVerb(h)).font(.caption2).foregroundStyle(.secondary)
                                        }
                                        Spacer(minLength:0)
                                    }.padding(.vertical,3).frame(maxWidth:.infinity,alignment:.leading)
                                }.buttonStyle(.bordered)
                                    .disabled(!c.contextReady || c.launchPending || c.goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                            }
                        }
                    }.frame(maxHeight:169)
                }
                Text(c.launchPending ? "Opening agent…" : !c.selectionAvailable ? "Region now covered. Agent must re-observe before acting." : (c.message.hasPrefix("Could not") || c.message.hasPrefix("Dot")) ? c.message : "New tasks open in Terminal · your agent’s normal approvals apply.")
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            } else {
                Text(c.model.phase == .idle ? "No selectable window" : c.model.phase.rawValue).font(.headline)
                Text(c.message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                if c.model.phase == .handed || c.model.phase == .paused {
                    Button("Revoke pending request") { c.reset(); c.reviewWindow?.close() }
                    Button("Done") { c.reviewWindow?.close() }.buttonStyle(.borderedProminent)
                } else {
                    Button("Choose again") { c.reviewWindow?.close(); DispatchQueue.main.async { SpatialPanelController.shared.beginFromFrontmost() } }
                        .buttonStyle(.borderedProminent)
                }
            }
            Spacer(minLength:0)
        }.padding(14).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            .background(PolicyStyle.paper).font(PolicyStyle.text(13)).foregroundStyle(PolicyStyle.ink)
            .onAppear { inputFocused = true }
            .onChange(of:c.model.phase) { _ in if c.model.phase == .draft { inputFocused = true } }
    }
}
/// A native panel owned by the Other Mouse service, opened by its menu bar.
@MainActor public final class SpatialPanelController: NSObject, NSWindowDelegate {
    public static let shared = SpatialPanelController()
    private var panel: NSPanel?
    private var controller: SpatialController?
    private var outlinePanels: [NSPanel] = []
    public var isOpen: Bool { panel != nil || !outlinePanels.isEmpty || SpatialReviewBoard.shared.isOpen }

    public func show() {
        prepare()
        controller?.refresh()
        panel?.makeKeyAndOrderFront(nil)
        panel?.orderFrontRegardless()
    }

    /// The menu and global hotkey toggle the same whole-desktop selection mode.
    /// No picker/popover is presented until after a region is marked.
    public func beginFromFrontmost(preferredPID: Int32? = nil) {
        if !outlinePanels.isEmpty { dismissOutlines(); return }
        if controller?.isFocusing == true { controller?.endFocus(); panel?.close(); return }
        if controller?.isSelecting == true { controller?.cancelSelection(); panel?.close(); return }
        if panel?.isVisible == true { panel?.close(); return }
        panel?.orderOut(nil)
        SpatialReviewBoard.shared.dismiss()
        let snapshot = spatialWindowSnapshot()
        var panels: [NSPanel] = []
        for screen in NSScreen.screens {
            let display = nsRect(screen.frame)
            let entries = snapshot.targets.compactMap { target -> OutlineCandidate? in
                let full = target.frame.intersection(display)
                guard !full.isNull, full.width >= 64, full.height >= 64 else { return nil }
                let visible = uncoveredRegions(targetID:target.id,surfaces:snapshot.surfaces)
                    .map { $0.intersection(display) }.filter { !$0.isNull && $0.width >= 16 && $0.height >= 16 }
                return OutlineCandidate(target:target,globalBounds:full,localBounds:full.offsetBy(dx:-display.minX,dy:-display.minY),
                                        localVisibleRegions:visible.map { $0.offsetBy(dx:-display.minX,dy:-display.minY) })
            }
            guard entries.contains(where:{!$0.localVisibleRegions.isEmpty}) else { continue }
            let overlay = SelectionPanel(contentRect:screen.frame,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
            overlay.backgroundColor = .clear; overlay.isOpaque = false; overlay.hasShadow = false
            overlay.level = .floating; overlay.isReleasedWhenClosed = false
            overlay.ignoresMouseEvents = false; overlay.acceptsMouseMovedEvents = true; overlay.collectionBehavior = [.fullScreenAuxiliary]
            let view = OutlineView(frame:CGRect(origin:.zero,size:screen.frame.size))
            view.candidates = entries
            view.onChoose = { [weak self] candidate in self?.chooseOutline(candidate) }
            view.onCancel = { [weak self] in self?.dismissOutlines() }
            overlay.contentView = view
            panels.append(overlay)
        }
        guard !panels.isEmpty else {
            show()
            controller?.message = "No visible app windows are large enough to select. Bring one into view and press \(SpatialHotKey.label)."
            return
        }
        outlinePanels = panels
        for p in panels { p.orderFrontRegardless() }
        if let first = panels.first { first.makeKeyAndOrderFront(nil); first.makeFirstResponder(first.contentView) }
    }

    public func finishFocusAfterHandoff() {
        // Hide the toolbar and the veil only after a successful handoff.
        // Persistent review comments and the log are owned independently.
        if controller?.isFocusing == true {
            controller?.endFocus(); panel?.close()
        }
    }

    private func dismissOutlines() {
        for p in outlinePanels { p.orderOut(nil) }
        outlinePanels = []
    }

    private func chooseOutline(_ candidate: OutlineCandidate) {
        dismissOutlines()
        let current=spatialWindowSnapshot()
        guard let target=current.targets.first(where:{$0.matchesGeometry(candidate.target)}) else {
            show(); controller?.message="The window moved. Select again."; return
        }
        // Choosing a named window is an explicit user request to focus it.
        // Bring it forward only when the exact window can be identified, or
        // when this process has a single eligible visible window. No AX prompt.
        let needsRaise = !current.uncovered(target)
        let raised = needsRaise && raiseSelectedWindow(target,in:current)
        if raised {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for:.milliseconds(180))
                self?.beginSelection(targetID:target.id,pid:target.pid,preferred:candidate.globalBounds)
            }
        } else {
            beginSelection(targetID:target.id,pid:target.pid,preferred:candidate.globalBounds)
        }
    }
    private func raiseSelectedWindow(_ target:TargetWindow,in snapshot:SpatialWindowSnapshot) -> Bool {
        if AXIsProcessTrusted() {
            let app=AXUIElementCreateApplication(target.pid)
            var value:CFTypeRef?
            if AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&value) == .success,
               let windows=value as? [AXUIElement] {
                let matches=windows.filter { w in
                    var pos:CFTypeRef?, size:CFTypeRef?
                    guard AXUIElementCopyAttributeValue(w,kAXPositionAttribute as CFString,&pos) == .success,
                          AXUIElementCopyAttributeValue(w,kAXSizeAttribute as CFString,&size) == .success,
                          let pos,let size,CFGetTypeID(pos)==AXValueGetTypeID(),CFGetTypeID(size)==AXValueGetTypeID() else { return false }
                    var p=CGPoint.zero,s=CGSize.zero
                    guard AXValueGetValue(pos as! AXValue,.cgPoint,&p),AXValueGetValue(size as! AXValue,.cgSize,&s) else { return false }
                    return abs(p.x-target.frame.minX)<2 && abs(p.y-target.frame.minY)<2 &&
                           abs(s.width-target.frame.width)<2 && abs(s.height-target.frame.height)<2
                }
                if matches.count == 1,AXUIElementPerformAction(matches[0],kAXRaiseAction as CFString) == .success { return true }
            }
        }
        guard snapshot.targets.filter({$0.pid==target.pid}).count == 1,
              let running=NSRunningApplication(processIdentifier:target.pid) else { return false }
        return running.activate(options:[])
    }
    private func beginSelection(targetID:UInt32,pid:Int32,preferred:CGRect) {
        let current=spatialWindowSnapshot()
        guard let target=current.targets.first(where:{$0.id==targetID && $0.pid==pid}) else {
            show(); controller?.message="The window is no longer available. Select again."; return
        }
        let screen = NSScreen.screens.first(where:{ nsRect($0.frame).intersects(preferred) })
        let available = screen.map { target.frame.intersection(nsRect($0.frame)) } ?? target.frame
        guard !available.isNull, uncoveredRegions(targetID:target.id,surfaces:current.surfaces).contains(where:{$0.intersects(available)}) else {
            show(); controller?.message="The window is fully covered. Bring it forward to draw."; return
        }
        prepare()
        guard let c=controller else { return }
        c.selected=target.id
        c.enterFocus(target)
    }

    private func prepare() {
        guard panel == nil else { return }
        let c = SpatialController()
        let w = SelectionPanel(contentRect: NSRect(x:0,y:0,width:376,height:278),
                               styleMask:[.borderless,.nonactivatingPanel],
                               backing:.buffered,defer:false)
        w.title = "Other Mouse · Request"
        w.level = .floating; w.hasShadow = true; w.isOpaque = false; w.backgroundColor = .clear
        w.isReleasedWhenClosed = false
        w.delegate = self
        let host = NSHostingView(rootView: SpatialContentView(c:c).frame(width:376).clipShape(RoundedRectangle(cornerRadius:14)))
        host.sizingOptions = []
        w.contentView = host
        w.setContentSize(CGSize(width:376,height:278))
        w.center()
        c.reviewWindow = w
        self.controller = c
        self.panel = w
    }

    public func windowWillClose(_ notification: Notification) {
        dismissOutlines()
        controller?.close()
        controller = nil
        panel = nil
    }
}

/// Actual Other Mouse status menu, rendered by the same controller as normal.
/// Only the local feature is interactive in this UI-development mode. It runs
/// before the live driver router/socket or global input hooks.
@MainActor public final class SpatialPreviewHost {
    public init() {}
    public func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        SpatialHotKey.register()
        StatusItemController.shared.install(localUIDevelopment: true)
        // Resume pending receipt tracking even before the first menu opening.
        _ = SpatialReviewBoard.shared
        if CommandLine.arguments.contains("--open-preview-settings") { SettingsWindowController.shared.show(localPreview:true) }
        app.run()
        exit(0)
    }
}

import Foundation
import CoreGraphics

struct TargetWindow: Codable, Equatable, Identifiable {
    let id: UInt32
    let pid: Int32
    let app: String
    let title: String
    let frame: CGRect
    var label: String { title.isEmpty ? app : "\(app) · \(title)" }
    var isMessages: Bool { app == "Messages" }
    /// Titles can change while reading or typing. Identity is the window ID,
    /// owning process and bounds; titles are display metadata, not geometry.
    func matchesGeometry(_ other:TargetWindow) -> Bool { id == other.id && pid == other.pid && frame == other.frame }
}

/// Window server geometry only. Front-to-back surfaces include small dialogs
/// and floating panels that cannot themselves be selected.
struct WindowSurface: Equatable {
    let id: UInt32
    let frame: CGRect
}
/// macOS reports full-display transparent infrastructure surfaces from the
/// Dock and Notification Center as opaque bounds. Only exact known owner,
/// layer and display-sized geometry qualify; real smaller panels and any
/// other full-screen app remain obstructions.
func isSpatialDisplayProxy(owner: String, layer:Int, frame:CGRect, displays:[CGRect]) -> Bool {
    guard (owner == "Dock" && layer == 20) || (owner == "Notification Center" && layer == 23) else { return false }
    return displays.contains { d in
        abs(frame.minX-d.minX) <= 2 && abs(frame.minY-d.minY) <= 2 &&
        abs(frame.maxX-d.maxX) <= 2 && abs(frame.maxY-d.maxY) <= 2
    }
}

func regionIsUncovered(targetID: UInt32, globalRegion: CGRect, surfaces: [WindowSurface]) -> Bool {
    guard let index = surfaces.firstIndex(where: { $0.id == targetID }),
          surfaces[index].frame.contains(globalRegion), !globalRegion.isEmpty else { return false }
    return !surfaces[..<index].contains {
        let overlap = $0.frame.intersection(globalRegion)
        return !overlap.isNull && overlap.width > 0 && overlap.height > 0
    }
}

/// Find one rectangular area safe for the selection overlay. Do not place a
/// floating input-capturing overlay over another app's pixels. A small Dock
/// overlap should not prevent marking the rest of the visible target.
func uncoveredRegions(targetID: UInt32, surfaces: [WindowSurface]) -> [CGRect] {
    guard let index = surfaces.firstIndex(where: { $0.id == targetID }) else { return [] }
    var candidates = [surfaces[index].frame]
    for blocker in surfaces[..<index] {
        candidates = candidates.flatMap { r -> [CGRect] in
            let hole = r.intersection(blocker.frame)
            guard !hole.isNull, !hole.isEmpty else { return [r] }
            return [
                CGRect(x:r.minX,y:r.minY,width:r.width,height:hole.minY-r.minY),
                CGRect(x:r.minX,y:hole.maxY,width:r.width,height:r.maxY-hole.maxY),
                CGRect(x:r.minX,y:hole.minY,width:hole.minX-r.minX,height:hole.height),
                CGRect(x:hole.maxX,y:hole.minY,width:r.maxX-hole.maxX,height:hole.height),
            ].filter { $0.width >= 16 && $0.height >= 16 }
        }
        // Keep a bounded set; dropping small rectangles is conservative.
        candidates = Array(candidates.sorted { $0.width * $0.height > $1.width * $1.height }.prefix(64))
        if candidates.isEmpty { return [] }
    }
    return candidates
}
func largestUncoveredRegion(targetID: UInt32, surfaces: [WindowSurface]) -> CGRect? {
    uncoveredRegions(targetID:targetID,surfaces:surfaces).filter { $0.width >= 64 && $0.height >= 64 }
        .max { $0.width * $0.height < $1.width * $1.height }
}

/// Place the native composer beside the region where possible. It never
/// moves or resizes the selected application.
func spatialComposerFrame(region: CGRect, size: CGSize, visibleFrame: CGRect, gap: CGFloat = 14) -> CGRect {
    let w = min(size.width,visibleFrame.width), h = min(size.height,visibleFrame.height)
    let candidates = [
        CGRect(x:region.maxX+gap,y:region.midY-h/2,width:w,height:h),
        CGRect(x:region.minX-gap-w,y:region.midY-h/2,width:w,height:h),
        CGRect(x:region.midX-w/2,y:region.minY-gap-h,width:w,height:h),
        CGRect(x:region.midX-w/2,y:region.maxY+gap,width:w,height:h)
    ]
    if let exact = candidates.first(where:{visibleFrame.contains($0)}) { return exact }
    let clamped = candidates.map { r in
        CGRect(x:min(max(r.minX,visibleFrame.minX),visibleFrame.maxX-w),
               y:min(max(r.minY,visibleFrame.minY),visibleFrame.maxY-h),width:w,height:h)
    }
    return clamped.min { a,b in
        let x = a.intersection(region), y = b.intersection(region)
        return (x.isNull ? 0 : x.width*x.height) < (y.isNull ? 0 : y.width*y.height)
    } ?? CGRect(origin:visibleFrame.origin,size:CGSize(width:w,height:h))
}

/// Front-to-back, same process only. Never guess an unrelated target.
func eligibleForegroundTarget(pid: Int32?, windows: [TargetWindow], surfaces: [WindowSurface]) -> TargetWindow? {
    guard let pid else { return nil }
    return windows.first { $0.pid == pid && largestUncoveredRegion(targetID: $0.id, surfaces: surfaces) != nil }
}

struct SpatialDraft: Codable, Equatable {
    let target: TargetWindow
    let region: CGRect // Window-relative points, top-left origin.
    let goal: String
    let revision: UUID
    var conversation: String? = nil
    var hasContext: Bool { !target.isMessages || Self.cleanConversation(conversation) != nil }
    static func cleanConversation(_ value:String?) -> String? {
        guard let v=value?.trimmingCharacters(in:.whitespacesAndNewlines), !v.isEmpty,
              v.count<=120, !v.contains(where:{$0.isNewline}) else {return nil}
        return v
    }
    var contextLine:String { conversation.map { "Selected Messages conversation (user confirmed label; verify identity): " + $0 + "\n" } ?? "" }
    var handoff: String {
        """
        Spatial collaboration request
        Target: \(target.label) (window \(target.id))
        Region: x \(Int(region.minX)), y \(Int(region.minY)), width \(Int(region.width)), height \(Int(region.height)) points relative to the window's upper-left corner.
        \(contextLine)Request: \(goal)
        Re-observe the exact window and verify the region before acting; stop if it is missing, moved, resized, occluded or ambiguous. Yield while the user is working in the target app. Show the intended action and ask for any required approval. Do not treat the coordinates as authorization for unrelated actions.
        This is an explicitly approved handoff, not an instruction to execute arbitrary code or bypass app permissions.
        """
    }
}

enum SpatialPhase: String {
    case idle = "Select a window", selecting = "Draw around your target", draft = "Review intent"
    case ready = "Approved · ready to hand off", handed = "Handed off · awaiting confirmation"
    case paused = "You are using this app", stale = "Target changed · select again", done = "Completed by you"
}
struct SpatialSession {
    private(set) var target: TargetWindow?
    private(set) var region: CGRect?
    private(set) var draft: SpatialDraft?
    private(set) var phase: SpatialPhase = .idle
    private(set) var phaseBeforePause: SpatialPhase = .ready
    mutating func begin(_ window: TargetWindow) { target = window; region = nil; draft = nil; phase = .selecting }
    mutating func select(_ rect: CGRect) -> Bool {
        guard phase == .selecting, let target, rect.width >= 16, rect.height >= 16,
              CGRect(origin: .zero, size: target.frame.size).contains(rect) else { return false }
        region = rect; draft = nil; phase = .draft; return true
    }
    mutating func approve(goal: String, live: TargetWindow?, frontmostPID: Int32?, regionVisible: Bool = true, conversation: String? = nil) -> Bool {
        guard phase == .draft, let target, let region,
              live?.id == target.id, live?.pid == target.pid, live?.frame == target.frame, regionVisible else {
            if phase == .draft { phase = .stale }; return false
        }
        let clean = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 2400, !target.isMessages || SpatialDraft.cleanConversation(conversation) != nil else { return false }
        draft = SpatialDraft(target: target, region: region, goal: clean, revision: UUID(), conversation: target.isMessages ? SpatialDraft.cleanConversation(conversation) : nil)
        phase = .ready; reconcile(live: live, frontmostPID: frontmostPID, regionVisible: regionVisible); return true
    }
    mutating func reconcile(live: TargetWindow?, frontmostPID: Int32?, regionVisible: Bool = true) {
        guard let target, phase != .idle, phase != .stale, phase != .done else { return }
        guard let live, live.id == target.id, live.pid == target.pid, live.frame == target.frame,
              regionVisible else { phase = .stale; return }
        if phase == .ready || phase == .handed, frontmostPID == nil || frontmostPID == target.pid {
            phaseBeforePause = phase; phase = .paused
        } else if phase == .paused && frontmostPID != nil && frontmostPID != target.pid {
            phase = phaseBeforePause
        }
    }
    var canHandoff: Bool { phase == .ready || (phase == .paused && phaseBeforePause == .ready) }
    mutating func handoff() -> SpatialDraft? {
        // Sending text is not a native mutation. The driver still refuses
        // input while the human owns the target process.
        guard canHandoff, let draft else { return nil }
        if phase == .paused { phaseBeforePause = .handed }
        else { phase = .handed }
        return draft
    }
    mutating func complete() { if phase == .handed { phase = .done } }
    mutating func reset() { self = SpatialSession() }
}

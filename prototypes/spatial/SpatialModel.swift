import Foundation
import CoreGraphics

struct TargetWindow: Codable, Equatable, Identifiable {
    let id: UInt32
    let pid: Int32
    let app: String
    let title: String
    let frame: CGRect
    var label: String { title.isEmpty ? app : "\(app) · \(title)" }
}

/// Window server geometry only. Front-to-back surfaces include small dialogs
/// and floating panels that cannot themselves be selected.
struct WindowSurface: Equatable {
    let id: UInt32
    let frame: CGRect
}
func regionIsUncovered(targetID: UInt32, globalRegion: CGRect, surfaces: [WindowSurface]) -> Bool {
    guard let index = surfaces.firstIndex(where: { $0.id == targetID }),
          surfaces[index].frame.contains(globalRegion), !globalRegion.isEmpty else { return false }
    return !surfaces[..<index].contains { $0.frame.intersects(globalRegion) }
}

struct SpatialDraft: Codable, Equatable {
    let target: TargetWindow
    let region: CGRect // Window-relative points, top-left origin.
    let goal: String
    let revision: UUID
    var handoff: String {
        """
        Spatial collaboration request
        Target: \(target.label) (window \(target.id))
        Region: x \(Int(region.minX)), y \(Int(region.minY)), width \(Int(region.width)), height \(Int(region.height)) points relative to the window's upper-left corner.
        Request: \(goal)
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
    mutating func approve(goal: String, live: TargetWindow?, frontmostPID: Int32?, regionVisible: Bool = true) -> Bool {
        guard phase == .draft, let target, let region,
              live?.id == target.id, live?.pid == target.pid, live?.frame == target.frame, regionVisible else {
            if phase == .draft { phase = .stale }; return false
        }
        let clean = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 2400 else { return false }
        draft = SpatialDraft(target: target, region: region, goal: clean, revision: UUID())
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
    mutating func handoff() -> SpatialDraft? {
        guard phase == .ready, let draft else { return nil }
        phase = .handed; return draft
    }
    mutating func complete() { if phase == .handed { phase = .done } }
    mutating func reset() { self = SpatialSession() }
}

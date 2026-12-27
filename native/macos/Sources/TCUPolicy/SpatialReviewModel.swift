import Foundation
import CoreGraphics

/// Fingerprinted accessibility identity. No raw UI text is stored or sent.
struct SpatialElementAnchor:Codable,Equatable {
    let role:String
    let signature:String
    let originalRegion:CGRect
}
struct SpatialElementObservation:Equatable {
    let role:String
    let signature:String
    let frame:CGRect
}
enum SpatialAnchorMatching {
    static func capture(point:CGPoint, candidates:[SpatialElementObservation], original:CGRect) -> SpatialElementAnchor? {
        let hits=candidates.filter{$0.frame.contains(point) && !$0.frame.isEmpty}
        guard let hit=hits.min(by:{$0.frame.width*$0.frame.height < $1.frame.width*$1.frame.height}),
              candidates.filter({$0.signature==hit.signature && $0.role==hit.role}).count==1 else {return nil}
        return SpatialElementAnchor(role:hit.role,signature:hit.signature,originalRegion:original)
    }
    static func resolve(_ anchor:SpatialElementAnchor,in candidates:[SpatialElementObservation]) -> CGRect? {
        let matches=candidates.filter{$0.signature==anchor.signature && $0.role==anchor.role}
        guard matches.count==1 else {return nil}
        return matches[0].frame
    }
}

/// A numbered comment refers to the original exact window and region, not
/// captured pixels or a persistent accessibility node.
struct SpatialReviewNote: Identifiable, Equatable, Codable {
    let id: UUID
    let number: Int
    var draft: SpatialDraft
    var assignedTo: String?
    var copied = false
    var requiresRetag: Bool?
    var handoffID: UUID?
    var anchor: SpatialElementAnchor?
}
struct SpatialReviewModel: Codable {
    private(set) var notes: [SpatialReviewNote] = []
    private var nextNumber = 1
    mutating func add(_ draft: SpatialDraft,anchor:SpatialElementAnchor?=nil) -> Bool {
        guard notes.count < 20, !notes.contains(where:{$0.id == draft.revision}), !draft.goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              draft.goal.count <= 1200, draft.region.width >= 16, draft.region.height >= 16,
              CGRect(origin:.zero,size:draft.target.frame.size).contains(draft.region) else { return false }
        notes.append(SpatialReviewNote(id:draft.revision,number:nextNumber,draft:draft,anchor:anchor))
        nextNumber += 1
        return true
    }
    mutating func edit(_ id:UUID, text:String) {
        guard let i = notes.firstIndex(where:{$0.id == id && $0.assignedTo == nil}),
              text.count <= 1200 else { return }
        let d = notes[i].draft
        notes[i].draft = SpatialDraft(target:d.target,region:d.region,goal:text,revision:d.revision,conversation:d.conversation)
        notes[i].copied = false
    }
    mutating func invalidateRestoredAnchors() { for i in notes.indices { notes[i].requiresRetag=true } }
    mutating func remove(_ id:UUID) { notes.removeAll { $0.id == id } }
    mutating func markAssigned(_ ids:Set<UUID>,to agent:String,receiptID:UUID?=nil) {
        for i in notes.indices where ids.contains(notes[i].id) && notes[i].assignedTo == nil { notes[i].assignedTo = agent; notes[i].handoffID=receiptID }
    }
    mutating func markCopied(_ ids:Set<UUID>) { for i in notes.indices where ids.contains(notes[i].id) { notes[i].copied = true } }
    var pending:[SpatialReviewNote] { notes.filter { $0.assignedTo == nil } }
    func eligible(live:[TargetWindow],rematched:[UUID:SpatialDraft]=[:]) -> [SpatialReviewNote] {
        pending.compactMap { original in
            guard original.draft.hasContext, original.requiresRetag != true,!original.draft.goal.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {return nil}
            var note=original
            if original.anchor != nil {
                guard let d=rematched[note.id],live.contains(where:{$0.matchesGeometry(d.target)}) else {return nil}
                note.draft=SpatialDraft(target:d.target,region:d.region,goal:original.draft.goal,revision:original.id,conversation:original.draft.conversation)
            } else if !live.contains(where:{$0.matchesGeometry(note.draft.target)}) {return nil}
            return note
        }
    }
    static func prompt(for notes:[SpatialReviewNote]) -> String {
        let header = "Other Mouse desktop review: \(notes.count) explicitly selected comments. Work in order. Re-observe each exact window and region, and skip any that moved, resized, became obscured or do not match. Coordinates describe the original selection, not pixels or DOM nodes. Yield to the user; normal permissions and approval checks apply. Report results by comment number.\n"
        let lines = notes.map { n in
            let d = n.draft, r = d.region
            return """
            # Comment \(n.number)
            Target: \(d.target.label) (window \(d.target.id))
            Region: x \(Int(r.minX)), y \(Int(r.minY)), width \(Int(r.width)), height \(Int(r.height)) points relative to the window top-left.
            Anchor: \(n.anchor.map { "Accessibility "+$0.role+" uniquely re-matched; verify it again before acting." } ?? "Region only; no element identity.")
            \(d.contextLine)Request: \(d.goal)
            """
        }
        return ([header]+lines).joined(separator:"\n\n")
    }
}

struct SpatialReviewReceipt: Identifiable, Codable, Equatable {
    enum Status: String, Codable { case copied="Copied", queued="Queued", retrieved="Retrieved", opened="Opened agent", failed="Could not open", expired="Expired", submitted="Submitted to Messages", unconfirmed="Delivery unconfirmed", localQueued="Queued for Dot in ChatGPT", localReceived="Received by Dot", resolved="Resolved", needsReview="Needs review", blocked="Blocked", userResolved="Marked resolved by you" }
    let id: UUID
    let date: Date
    let destination: String
    let prompt: String
    var status: Status
    var outcome:String? = nil
    var events:[SpatialReviewEvent]? = nil
    var awaitsDotResult:Bool {
        destination == "Dot · ChatGPT" && [.localQueued,.localReceived,.needsReview,.blocked].contains(status)
    }
}
struct SpatialReviewEvent:Codable,Equatable,Identifiable {
    var id=UUID()
    let date:Date
    let status:SpatialReviewReceipt.Status
    let outcome:String?
}
struct SpatialReviewState: Codable {
    var review = SpatialReviewModel()
    var receipts: [SpatialReviewReceipt] = []
    var bootToken: String?
    mutating func record(_ r:SpatialReviewReceipt) {
        var entry=r
        if let i=receipts.firstIndex(where:{$0.id==r.id}) {
            let old=receipts[i]
            var history=old.events ?? [SpatialReviewEvent(date:old.date,status:old.status,outcome:old.outcome)]
            if old.status != r.status || old.outcome != r.outcome {
                history.append(SpatialReviewEvent(date:Date(),status:r.status,outcome:r.outcome))
            }
            entry.events=history; receipts[i]=entry
        } else {
            entry.events=[SpatialReviewEvent(date:r.date,status:r.status,outcome:r.outcome)]
            receipts.insert(entry,at:0)
        }
        // Unbounded user-owned history; never silently discard prior receipts.
    }
}

/// Map status is derived only from recorded receipts, not inferred agent activity.
struct SpatialWindowSummary:Equatable {
    let target:TargetWindow
    let count:Int
    let state:String
    let noteID:UUID
    let tone:String
    static func summaries(notes:[SpatialReviewNote],receipts:[SpatialReviewReceipt]) -> [Self] {
        Dictionary(grouping:notes,by:{"\($0.draft.target.pid):\($0.draft.target.id)"}).values.compactMap { group in
            guard let first=group.first else {return nil}
            let statuses=group.compactMap { n in receipts.first(where:{$0.id==n.handoffID})?.status }
            let state:String,tone:String
            if statuses.contains(.blocked) || statuses.contains(.needsReview) || statuses.contains(.failed) { state="Needs review";tone="warning" }
            else if statuses.contains(.localReceived) || statuses.contains(.retrieved) { state="Received";tone="active" }
            else if statuses.contains(.localQueued) || statuses.contains(.queued) { state="Queued";tone="active" }
            else if statuses.contains(.opened) || statuses.contains(.submitted) || statuses.contains(.unconfirmed) { state="Sent · unverified";tone="active" }
            else if group.contains(where:{$0.assignedTo==nil}) { state="Comments";tone="draft" }
            else if statuses.count==group.count && statuses.allSatisfy({$0 == .resolved || $0 == .userResolved}) { state="Resolved";tone="done" }
            else { state="Review";tone="draft" }
            return Self(target:first.draft.target,count:group.count,state:state,noteID:first.id,tone:tone)
        }.sorted{$0.target.id<$1.target.id}
    }
}

/// A page is a window plus the confirmed conversation/title captured at tagging.
/// When macOS exposes no title, this remains a window-level group (not a browser-tab identity).
struct SpatialReviewPage: Identifiable,Equatable {
    let id:String
    let label:String
    let count:Int
    static func key(_ note:SpatialReviewNote)->String {
        let d=note.draft
        return "\(d.target.pid):\(d.target.id):" + (d.conversation ?? d.target.title)
    }
    static func groups(_ notes:[SpatialReviewNote])->[Self] {
        let groups=Dictionary(grouping:notes,by:key)
        return groups.compactMap { key,values in
            guard let n=values.first else {return nil}
            let d=n.draft
            let context=d.conversation ?? d.target.title
            return Self(id:key,label:context.isEmpty ? d.target.app : d.target.app+" · "+context,count:values.count)
        }.sorted { $0.label == $1.label ? $0.id<$1.id : $0.label.localizedStandardCompare($1.label) == .orderedAscending }
    }
    static func selected(_ notes:[SpatialReviewNote],scope:String?)->[SpatialReviewNote] {
        guard let scope else {return notes}
        return notes.filter { key($0)==scope }
    }
}

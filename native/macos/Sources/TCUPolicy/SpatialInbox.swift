import Foundation
import TCUProtocol

/// The authenticated local host's PID + unguessable conversation ID are the
/// recipient, never an app name or broadcast channel.
struct SpatialRecipient: Hashable, Sendable, Identifiable {
    let pid: Int32
    let conversation: String
    var id: String { "\(pid):\(conversation)" }
}
/// In-memory, bound, single-use handoff. Nothing is written to disk, broadcast,
/// or sent to a model by this queue; the selected agent retrieves it explicitly.
struct SpatialInbox {
    private struct Entry {
        let draft: SpatialDraft
        let expiry: Date
    }
    private var entries: [SpatialRecipient: Entry] = [:]
    private var claimed: [UUID] = []
    mutating func enqueue(_ draft: SpatialDraft, to recipient: SpatialRecipient, now: Date = Date()) -> Bool {
        prune(now: now)
        guard recipient.pid > 1, !recipient.conversation.isEmpty, !draft.goal.isEmpty,
              draft.handoff.count <= 8000, entries[recipient] == nil, entries.count < 16 else { return false }
        entries[recipient] = Entry(draft:draft,expiry:now.addingTimeInterval(120))
        return true
    }
    mutating func claim(for recipient: SpatialRecipient, now: Date = Date(),
                        validate: (SpatialDraft) -> Bool = { _ in true }) -> TCUSpatialClaimResult {
        prune(now: now)
        guard let entry = entries.removeValue(forKey:recipient), validate(entry.draft) else { return TCUSpatialClaimResult() }
        claimed.append(entry.draft.revision)
        if claimed.count > 32 { claimed.removeFirst() }
        return TCUSpatialClaimResult(task:entry.draft.handoff,revision:entry.draft.revision)
    }
    enum DeliveryStatus { case queued, claimed, unavailable }
    mutating func status(revision: UUID, now: Date = Date()) -> DeliveryStatus {
        prune(now: now)
        if claimed.contains(revision) { return .claimed }
        if entries.values.contains(where: { $0.draft.revision == revision }) { return .queued }
        return .unavailable
    }
    mutating func cancel(revision: UUID) {
        entries = entries.filter { $0.value.draft.revision != revision }
    }
    mutating func prune(now: Date = Date()) { entries = entries.filter { $0.value.expiry > now } }
}
/// Recent opt-in tool calls establish support; active app sessions alone do not.
struct SpatialHandoffRegistry {
    private var registered: [SpatialRecipient:Date] = [:]
    mutating func register(_ recipient:SpatialRecipient, now:Date = Date()) {
        prune(now:now)
        guard recipient.pid > 1, !recipient.conversation.isEmpty,
              registered[recipient] != nil || registered.count < 64 else { return }
        registered[recipient] = now.addingTimeInterval(600)
    }
    mutating func ready(active:Set<SpatialRecipient>, now:Date = Date()) -> Set<SpatialRecipient> {
        prune(now:now)
        return Set(registered.keys).intersection(active)
    }
    private mutating func prune(now:Date) { registered = registered.filter { $0.value > now } }
}
@MainActor final class SpatialInboxCoordinator {
    static let shared = SpatialInboxCoordinator()
    private var queue = SpatialInbox()
    // A settings row or observed app session does not prove this host supports
    // retrieval. Only a recent authenticated call to the opt-in claim tool does.
    private var registry = SpatialHandoffRegistry()
    func readyRecipients(now:Date = Date()) -> Set<SpatialRecipient> {
        let active = Set(PolicyEngine.shared.activeSessions.map { SpatialRecipient(pid:$0.senderPID,conversation:$0.conversation) })
        return registry.ready(active:active,now:now)
    }
    func submit(_ draft: SpatialDraft, to recipient: SpatialRecipient) -> Bool {
        // Revalidate that the agent is still a known, active authenticated session.
        guard readyRecipients().contains(recipient) else { return false }
        return queue.enqueue(draft,to:recipient)
    }
    func claim(pid: Int32, conversation: String) -> TCUSpatialClaimResult {
        let recipient = SpatialRecipient(pid:pid,conversation:conversation)
        registry.register(recipient)
        return queue.claim(for: recipient) { draft in
            let current = spatialWindowSnapshot()
            return current.targets.contains(where:{$0.matchesGeometry(draft.target)}) && current.uncovered(draft.target,region:draft.region)
        }
    }
    func cancel(revision: UUID) { queue.cancel(revision:revision) }
    func status(revision: UUID) -> SpatialInbox.DeliveryStatus { queue.status(revision:revision) }
}

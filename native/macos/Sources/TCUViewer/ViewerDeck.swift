import Foundation
import TCUProtocol

/// Stable order for paging, independent of which agent acted most recently.
struct ViewerDeck {
    enum ID: Hashable { case app(Int32), tab(UUID) }
    struct Card {
        let id: ID
        var app: AppRef?
        var owners: Set<String?>
    }
    private(set) var cards: [Card] = []
    private(set) var hidden: Set<ID> = []
    private var latest: ID?
    private var pinned: ID?

    mutating func update(_ app: AppRef) {
        let id = ID.app(app.pid)
        if let i = cards.firstIndex(where: { $0.id == id }) {
            if app.windowID != nil { cards[i].app = app }
            cards[i].owners.insert(app.session)
        } else {
            cards.append(Card(id: id, app: app, owners: [app.session]))
        }
        latest = id
    }

    mutating func update(tab: UUID, session: String) {
        let id = ID.tab(tab)
        if !cards.contains(where: { $0.id == id }) { cards.append(Card(id: id, owners: [session])) }
        latest = id
    }

    mutating func end(session: String?, app: Int32? = nil) {
        for i in cards.indices {
            if let app, cards[i].id != .app(app) { continue }
            cards[i].owners.remove(session)
        }
        cards.removeAll { $0.owners.isEmpty }
        prune()
    }

    mutating func remove(_ id: ID) {
        cards.removeAll { $0.id == id }
        prune()
    }

    private mutating func prune() {
        let remaining = Set(cards.map(\.id))
        hidden.formIntersection(remaining)
        if let pinned, !remaining.contains(pinned) { self.pinned = nil }
        if let latest, !remaining.contains(latest) { self.latest = nil }
    }

    mutating func dismiss(_ id: ID) {
        hidden.insert(id)
        if pinned == id { pinned = nil }
    }
    mutating func resetSelection() { hidden.removeAll(); pinned = nil }
    mutating func select(_ id: ID) { pinned = id }

    func selection(in visible: [ID], holding: ID?) -> ID? {
        for id in [holding, pinned, latest].compactMap({ $0 }) where visible.contains(id) { return id }
        return visible.last
    }
}

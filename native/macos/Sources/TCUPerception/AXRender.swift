import Foundation

// Tree transform, element IDs, rendering and diffing.

public enum AXRenderMode: Sendable { case auto, full }

public struct AXDiffThresholds: Sendable, Equatable {
    public var minSavedBytes: Int
    public var minSavedRatio: Double
    public init(minSavedBytes: Int = 1000, minSavedRatio: Double = 0.30) {
        self.minSavedBytes = minSavedBytes; self.minSavedRatio = minSavedRatio
    }
    /// Defaults overridable by `TCU_AX_DIFF_MIN_SAVED_BYTES` / `TCU_AX_DIFF_MIN_SAVED_RATIO`.
    public static var fromEnvironment: AXDiffThresholds {
        let env = ProcessInfo.processInfo.environment
        return AXDiffThresholds(
            minSavedBytes: env["TCU_AX_DIFF_MIN_SAVED_BYTES"].flatMap { Int($0) } ?? 1000,
            minSavedRatio: env["TCU_AX_DIFF_MIN_SAVED_RATIO"].flatMap { Double($0) } ?? 0.30)
    }
}

public enum AXText {
    public static let noChange = "There has been no change in the accessibility tree."
    public static let diffHeader = "The following is a diff from the previous accessibility tree with ~ and + representing changed and added elements, respectively. Removed elements are summarized by ID range."
    public static let focusedPrefix = "The focused UI element is "
    public static let selectionNote = "Note: Pay special attention to the content selected by the user."
    /// Children per node beyond this are cut and the parent line says `(showing 0-500 of N items)`.
    public static let maxChildren = 500
}

/// What a rendered element keeps for ID matching, diffing and element lookup.
public struct AXRenderedElement: Sendable {
    public var id: Int
    public var depth: Int
    /// Line without depth tabs and without the `(showing …)` suffix: what diffs compare.
    public var text: String
    public var suffix: String
    public var node: AXNode
}

/// Identity tree of one revision (for the next revision's ID matching).
struct AXIdentityNode: Sendable {
    var key: String
    var id: Int
    var children: [AXIdentityNode]
}

public struct AXRevision: Sendable {
    var identity: AXIdentityNode
    public var elements: [AXRenderedElement]
}

/// One lineage of revisions: IDs stay stable while identities persist.
public struct AXLineage: Sendable {
    public private(set) var previous: AXRevision?
    public var thresholds: AXDiffThresholds
    public init(thresholds: AXDiffThresholds = .fromEnvironment) { self.thresholds = thresholds }

    /// Renders `root` against the previous revision and makes it the new baseline. `noChange` is the
    /// sentinel for an unchanged tree (macOS passes its timed variant).
    public mutating func render(_ root: AXNode, mode: AXRenderMode, noChange: String = AXText.noChange) -> (text: String, revision: AXRevision) {
        let tree = AXTransform.run(root)
        let identity = AXRender.assignIDs(tree, previous: previous?.identity)
        var elements: [AXRenderedElement] = []
        AXRender.flatten(tree, identity, depth: 0, into: &elements)
        let trailer = AXRender.trailer(elements)
        var full = elements.map { String(repeating: "\t", count: $0.depth) + $0.text + $0.suffix + "\n" }.joined()
        if let trailer { full += "\n" + trailer }
        var text = full
        if mode == .auto, let previous {
            var candidate = AXRender.diff(old: previous.elements, new: elements) ?? noChange
            if let trailer { candidate += "\n" + trailer }
            let f = full.utf8.count, d = candidate.utf8.count
            if f - d >= thresholds.minSavedBytes, f > 0, Double(f - d) / Double(f) >= thresholds.minSavedRatio {
                text = candidate
            }
        }
        let revision = AXRevision(identity: identity, elements: elements)
        previous = revision
        return (text, revision)
    }

    public mutating func reset() { previous = nil }
}

/// Mutable working tree for the transform passes.
final class AXWork {
    var node: AXNode
    var children: [AXWork]
    var total: Int?
    /// Child count before text runs merged; single-item collapse looks at this (G[a, b] stays a container).
    var countBeforeMerge = 0
    init(_ node: AXNode, children: [AXWork], total: Int?) { self.node = node; self.children = children; self.total = total }
}

enum AXTransform {
    static func run(_ root: AXNode) -> AXWork {
        // Order matters: splice nested groups, merge text runs, collapse
        // single-child groups, then prune. A pruned root still renders (it is the window / web area).
        let work = capped(root)
        flattenRedundantHierarchy(work)
        mergeStaticText(work)
        mergeSingleItemGroups(work)
        work.children = work.children.compactMap(prune)
        return work
    }

    /// The child cap applies to the raw children, before any pruning.
    static func capped(_ n: AXNode) -> AXWork {
        let kids = n.children ?? []
        var bare = n; bare.children = nil; bare.totalChildren = nil
        let count = max(kids.count, n.totalChildren ?? 0)
        let total = count > AXText.maxChildren ? count : nil
        return AXWork(bare, children: kids.prefix(AXText.maxChildren).map(capped), total: total)
    }

    /// Drops non-descriptive leaves and empty disabled elements.
    static func prune(_ w: AXWork) -> AXWork? {
        w.children = w.children.compactMap(prune)
        if !w.children.isEmpty { return w }
        let n = w.node
        if n.isEnabled == false && n.title?.nonEmpty == nil && AXRender.labels(n).isEmpty { return nil }
        // Static text survives even when empty; the text merge drops empty runs.
        if n.role == "AXStaticText" { return w }
        if n.title?.nonEmpty != nil || n.description?.nonEmpty != nil || n.placeholderValue?.nonEmpty != nil { return w }
        if let v = n.value, !v.text.isEmpty { return w }
        if n.role == "AXImage" || n.isValueSettable == true || !(n.actions ?? []).isEmpty { return w }
        return nil
    }

    /// Inside a plain group, each non-empty plain child group is replaced by its children, one level only:
    /// spliced-in groups are not re-examined (G[G[G[a]], G[b]] keeps `a` and `b` apart).
    static func flattenRedundantHierarchy(_ w: AXWork) {
        if isPlainGroup(w.node) {
            w.children = w.children.flatMap { c in isPlainGroup(c.node) && !c.children.isEmpty ? c.children : [c] }
        }
        w.children.forEach(flattenRedundantHierarchy)
    }

    /// An unlabeled, non-interactive group with exactly one child is replaced by that child.
    static func mergeSingleItemGroups(_ w: AXWork) {
        for (i, child) in w.children.enumerated() {
            var c = child
            while isPlainGroup(c.node), c.countBeforeMerge == 1, c.children.count == 1 { c = c.children[0] }
            w.children[i] = c
            mergeSingleItemGroups(c)
        }
    }

    static func isPlainGroup(_ n: AXNode) -> Bool {
        n.role == "AXGroup" && n.title?.nonEmpty == nil && AXRender.labels(n).isEmpty && (n.actions ?? []).isEmpty
            && n.isFocused != true && n.isValueSettable != true && n.isSelected == nil && n.isDisclosable != true
    }

    /// Adjacent text runs inside a non-interactive parent join with a space.
    static func mergeStaticText(_ w: AXWork) {
        w.countBeforeMerge = w.children.count
        if (w.node.actions ?? []).isEmpty {
            var out: [AXWork] = []
            for c in w.children {
                if plainText(c) == "" { continue }
                if let last = out.last, let a = plainText(last), let b = plainText(c) {
                    if last.node.title?.nonEmpty != nil { last.node.title = a + " " + b } else { last.node.value = .string(a + " " + b) }
                } else {
                    out.append(c)
                }
            }
            w.children = out
        }
        w.children.forEach(mergeStaticText)
    }

    /// The text of a static text node that carries nothing but its text.
    static func plainText(_ w: AXWork) -> String? {
        let n = w.node
        guard n.role == "AXStaticText", w.children.isEmpty, (n.actions ?? []).isEmpty, n.isFocused != true,
              n.description == nil, n.help == nil, n.identifier == nil, n.valueDescription == nil,
              n.placeholderValue == nil, n.url == nil, n.isSelected == nil, n.isValueSettable != true else { return nil }
        if let t = n.title?.nonEmpty { return n.value == nil ? t : nil }
        if case .string(let s)? = n.value { return s }
        return n.value == nil ? "" : nil
    }
}

enum AXRender {
    /// Labels after the title, in rendered order:
    /// Description, URL, Help, Value, Details, Placeholder, ID.
    static func labels(_ n: AXNode) -> [(prefix: String, text: String)] {
        var out: [(String, String)] = []
        let isLink = n.role == "AXLink"
        if let s = n.description?.nonEmpty { out.append(("Description", s)) }
        if !isLink, let s = n.url?.nonEmpty { out.append(("URL", shortURL(s))) }
        if let s = n.help?.nonEmpty { out.append(("Help", s)) }
        if isLink, let s = n.url?.nonEmpty { out.append(("Value", shortURL(s))) }
        else if let v = n.value, !v.text.isEmpty { out.append(("Value", v.text)) }
        if let s = n.valueDescription?.nonEmpty { out.append(("Details", s)) }
        if let s = n.placeholderValue?.nonEmpty { out.append(("Placeholder", s)) }
        if let s = n.identifier?.nonEmpty { out.append(("ID", s)) }
        return out
    }

    static func states(_ n: AXNode) -> [String] {
        var s: [String] = []
        if let sel = n.isSelected { s.append(sel ? "selected" : "selectable") }
        if n.isEnabled == false { s.append("disabled") }
        if n.isDisclosable == true { s.append(n.isDisclosing == true ? "expanded" : "collapsed") }
        if n.isValueSettable == true {
            s.append("settable")
            if let t = n.value?.typeToken { s.append(t) }
        }
        return s
    }

    /// Human action names after `Secondary Actions:`; Expand/Collapse come from the disclosure state.
    static func secondaryActions(_ n: AXNode) -> [String] {
        var out: [String] = []
        if n.isDisclosable == true { out.append(n.isDisclosing == true ? "Collapse" : "Expand") }
        for a in n.actions ?? [] where a.name != "AXPress" {
            let name = a.description.isEmpty ? a.name : a.description
            if !out.contains(name) { out.append(name) }
        }
        return out
    }

    static func line(id: Int, _ n: AXNode) -> String {
        var parts = [String(id)]
        let role = n.roleDescription ?? n.role
        if !role.isEmpty { parts.append(role) }
        let states = states(n)
        if !states.isEmpty { parts.append("(" + states.joined(separator: ", ") + ")") }
        var items: [String] = []
        let rest = labels(n)
        let actions = secondaryActions(n)
        if let title = n.title?.nonEmpty {
            items.append(title)
            items += rest.map { "\($0.prefix): \($0.text)" }
        } else if rest.count == 1, actions.isEmpty {
            items.append(rest[0].text)   // a lone label prints bare
        } else {
            items += rest.map { "\($0.prefix): \($0.text)" }
        }
        if !actions.isEmpty { items.append("Secondary Actions: " + actions.joined(separator: ", ")) }
        if !items.isEmpty { parts.append(items.joined(separator: ", ")) }
        return parts.joined(separator: " ")
    }

    /// Scheme `http(s)://` and a leading `www.` are dropped; other schemes keep their prefix.
    static func shortURL(_ s: String) -> String {
        // Case-sensitive on purpose: upper-case schemes are left untouched.
        var prefix = "", rest = Substring(s)
        if rest.hasPrefix("https://") { rest = rest.dropFirst(8) }
        else if rest.hasPrefix("http://") { rest = rest.dropFirst(7) }
        else if let r = rest.range(of: "://") { prefix = String(rest[..<r.upperBound]); rest = rest[r.upperBound...] }
        if rest.hasPrefix("www.") { rest = rest.dropFirst(4) }
        return prefix + rest
    }

    // MARK: IDs

    /// Matched elements keep their ID (children aligned with Swift's `difference(from:)` on identity keys
    /// under matched parents); new elements take max(surviving ID) + 1 in pre-order.
    static func assignIDs(_ root: AXWork, previous: AXIdentityNode?) -> AXIdentityNode {
        var matched: [ObjectIdentifier: Int] = [:]
        func match(_ old: AXIdentityNode, _ new: AXWork) {
            matched[ObjectIdentifier(new)] = old.id
            let oldKeys = old.children.map(\.key), newKeys = new.children.map(\.node.key)
            var removed = Set<Int>(), inserted = Set<Int>()
            for change in newKeys.difference(from: oldKeys) {
                switch change {
                case .remove(let o, _, _): removed.insert(o)
                case .insert(let o, _, _): inserted.insert(o)
                }
            }
            let olds = old.children.indices.filter { !removed.contains($0) }
            let news = new.children.indices.filter { !inserted.contains($0) }
            for (o, n) in zip(olds, news) { match(old.children[o], new.children[n]) }
        }
        if let previous, previous.key == root.node.key { match(previous, root) }
        // With a previous revision the counter is at least 1, even when nothing matched.
        var next = previous == nil ? 0 : (matched.values.max() ?? 0) + 1
        func build(_ w: AXWork) -> AXIdentityNode {
            let id: Int
            if let m = matched[ObjectIdentifier(w)] { id = m } else { id = next; next += 1 }
            return AXIdentityNode(key: w.node.key, id: id, children: w.children.map(build))
        }
        return build(root)
    }

    static func flatten(_ w: AXWork, _ ident: AXIdentityNode, depth: Int, into out: inout [AXRenderedElement]) {
        let suffix = w.total.map { " (showing 0-\(AXText.maxChildren) of \($0) items)" } ?? ""
        out.append(AXRenderedElement(id: ident.id, depth: depth, text: line(id: ident.id, w.node), suffix: suffix, node: w.node))
        for (c, i) in zip(w.children, ident.children) { flatten(c, i, depth: depth + 1, into: &out) }
    }

    static func trailer(_ elements: [AXRenderedElement]) -> String? {
        guard let f = elements.first(where: { $0.node.isFocused == true }) else { return nil }
        var t = AXText.focusedPrefix + f.text + f.suffix
        if let sel = f.node.selectedText?.nonEmpty { t += "\nSelected text: ```\(sel)```\n" + AXText.selectionNote }
        return t
    }

    // MARK: Diff

    struct LineKey: Hashable { var id: Int; var depth: Int }

    /// nil when nothing changed. Lines are aligned by (ID, depth); a moved line counts as added.
    static func diff(old: [AXRenderedElement], new: [AXRenderedElement]) -> String? {
        let changes = new.map { LineKey(id: $0.id, depth: $0.depth) }
            .difference(from: old.map { LineKey(id: $0.id, depth: $0.depth) }).inferringMoves()
        var inserted = Set<Int>(), removedIDs: [Int] = []
        for change in changes {
            switch change {
            case .insert(let o, _, _): inserted.insert(o)
            case .remove(_, let k, let assoc): if assoc == nil { removedIDs.append(k.id) }
            }
        }
        let oldText = Dictionary(old.map { ($0.id, $0.text) }, uniquingKeysWith: { a, _ in a })
        var lines: [String] = []
        for (i, e) in new.enumerated() {
            let body = String(repeating: "\t", count: e.depth) + e.text + e.suffix
            if inserted.contains(i) { lines.append("+" + body) }
            else if oldText[e.id] != e.text { lines.append("~" + body) }
        }
        if lines.isEmpty && removedIDs.isEmpty { return nil }
        var out = [AXText.diffHeader]
        if !removedIDs.isEmpty { out.append("Removed element IDs: " + ranges(removedIDs.sorted())) }
        return (out + lines).joined(separator: "\n")
    }

    static func ranges(_ ids: [Int]) -> String {
        var parts: [String] = []
        var i = 0
        while i < ids.count {
            var j = i
            while j + 1 < ids.count, ids[j + 1] == ids[j] + 1 { j += 1 }
            parts.append(i == j ? "\(ids[i])" : "\(ids[i])-\(ids[j])")
            i = j + 1
        }
        return parts.joined(separator: ", ")
    }
}

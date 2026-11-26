import Foundation

/// Text inside web areas of native apps renders as Markdown. Applied at capture time only, so the generic
/// renderer and its test cases are untouched. Exact forms are best guesses.
///
/// Runs come from the captured children (static text, links, checkboxes), which carry the same
/// facts as WebKit's `AXAttributedStringForTextMarkerRange` runs (AXLink, AXBlockQuoteLevel, AXAttachment)
/// at zero extra IPC; read text markers when text must cross element boundaries.
enum AXWebText {
    struct Run: Equatable {
        var text = ""
        var url: String?
        /// A checkbox attachment (checklist item) and its state.
        var checked: Bool?
        var quoteLevel = 0
    }

    /// Links `[text](shortURL)`, checkboxes `checklist item[, completed]`, `> ` per block-quote level at line starts.
    static func markdown(_ runs: [Run]) -> String {
        var out = "", lineStart = true
        for r in runs {
            let s: String
            if let c = r.checked { s = c ? "checklist item, completed" : "checklist item" }
            else if let u = r.url?.nonEmpty { s = "[\(r.text)](\(AXRender.shortURL(u)))" }
            else { s = r.text }
            for (i, line) in s.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if i > 0 { out += "\n"; lineStart = true }
                if lineStart, !line.isEmpty { out += String(repeating: "> ", count: r.quoteLevel); lineStart = false }
                out += line
            }
        }
        return out
    }

    /// Roles whose `selectable` state and `Show Menu` action WebKit reports on every element.
    static let quietRoles: Set<String> = ["AXStaticText", "AXGroup", "AXHeading", "AXWebArea", "AXScrollArea", "AXList",
                                          "AXLink", "AXDisclosureTriangle"]

    /// Key of the synthetic Markdown text under a collapsed container (the store maps it to the container).
    static func textKey(_ container: String) -> String { container + "#md" }

    static func details(summary: String) -> String {
        "<details><summary>\(summary)</summary>(collapsed content is hidden)</details>"
    }

    /// One node inside a web area, after its children were captured (and rewritten):
    /// - a run of text with inline links or checkboxes becomes one `text` line of Markdown (the container's key);
    /// - a collapsed `<summary>` (disclosure triangle) reads `<details><summary>…</summary>(collapsed content is hidden)</details>`;
    /// - static text in a block quote gets `> ` per level;
    /// - WebKit marks every element `AXSelected=false` with a `Show Menu` action; on plain text containers that
    ///   is noise (and blocks group splicing), so both are dropped there.
    static func rewrite(_ n: inout AXNode, quoteLevels: [String: Int]) {
        if quietRoles.contains(n.role) {
            if n.isSelected == false { n.isSelected = nil }
            n.actions = n.actions?.filter { $0.name != "AXShowMenu" }.nonEmpty
        }
        // <summary>: its text child repeats the title and AXValue mirrors the state; a closed one reports
        // AXDisclosing=false / AXValue 0, an open one AXExpanded=1 / AXValue 1.
        if n.role == "AXDisclosureTriangle" {
            let open = n.isDisclosing == true || n.value == .int(1)
            if let kids = n.children, kids.allSatisfy({ $0.role == "AXStaticText" && $0.children == nil }) {
                n.title = n.title?.nonEmpty ?? kids.compactMap { $0.value?.text }.joined()
                n.children = nil
            }
            n.value = nil
            if !open, n.children == nil, let summary = n.title?.nonEmpty { n.title = details(summary: summary) }
            return
        }
        guard let kids = n.children else { return }
        let runs = n.role == "AXWebArea" ? nil : inlineRuns(kids, quoteLevels: quoteLevels)
        if let runs, runs.contains(where: { $0.url != nil || $0.checked != nil }),
           runs.contains(where: { $0.url == nil && $0.checked == nil && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }) {
            // The container stays (its own line or collapsed by mergeSingleItemGroups) so neighbouring
            // paragraphs and list items are not merged into one text run; a group's echo of its text goes.
            var t = AXNode(key: textKey(n.key), role: "AXStaticText")
            t.roleDescription = "text"
            t.value = .string(markdown(runs))
            t.frame = n.frame
            n.children = [t]
            if n.role == "AXGroup" { n.title = nil; n.value = nil; n.description = nil }
            return
        }
        n.children = kids.map { c in
            guard c.role == "AXStaticText", let q = quoteLevels[c.key], case .string(let s)? = c.value else { return c }
            var c = c
            c.value = .string(markdown([Run(text: s, quoteLevel: q)]))
            return c
        }
    }

    /// Runs for children that are all inline (text leaves, list markers, text-only links, checkbox leaves), else nil.
    static func inlineRuns(_ kids: [AXNode], quoteLevels: [String: Int]) -> [Run]? {
        var runs: [Run] = []
        for c in kids {
            let q = quoteLevels[c.key] ?? 0
            switch c.role {
            case "AXStaticText" where c.children == nil:
                runs.append(Run(text: c.value?.text ?? c.title ?? "", quoteLevel: q))
            case "AXListMarker" where c.children == nil:
                if let m = c.value?.text.nonEmpty { runs.append(Run(text: m + " ")) }
            case "AXCheckBox" where c.children == nil:
                runs.append(Run(checked: c.value == .int(1) || c.value == .bool(true)))
            case "AXLink":
                let texts = c.children ?? []
                guard texts.allSatisfy({ $0.role == "AXStaticText" && $0.children == nil }) else { return nil }
                let text = c.title?.nonEmpty ?? texts.compactMap { $0.value?.text }.joined()
                runs.append(Run(text: text, url: c.url ?? "", quoteLevel: q))
            default:
                return nil
            }
        }
        return runs
    }
}

extension Array {
    var nonEmpty: Self? { isEmpty ? nil : self }
}

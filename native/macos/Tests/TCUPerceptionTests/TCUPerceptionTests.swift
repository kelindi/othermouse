import Foundation
import Testing
@testable import TCUPerception

/// testdata/ax/generic/*.json rendered byte-exact to their .expected.txt snapshots.
let genericDir = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("testdata/ax/generic")

func genericCases() -> [String] {
    let files = (try? FileManager.default.contentsOfDirectory(atPath: genericDir.path)) ?? []
    return files.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
}

func renderCase(_ c: AXGenericCase) -> String {
    var t = AXDiffThresholds()
    if let b = c.thresholds?.bytes { t.minSavedBytes = b }
    if let r = c.thresholds?.ratio { t.minSavedRatio = r }
    var lineage = AXLineage(thresholds: t)
    return c.steps.enumerated().map { i, step in
        "=== step \(i)\n" + lineage.render(step.root, mode: step.full == true ? .full : .auto).text
    }.joined(separator: "\n")
}

@Test func corpusIsLargeEnough() {
    #expect(genericCases().count >= 25)
}

@Test(arguments: genericCases())
func genericCaseMatchesExpected(_ name: String) throws {
    let data = try Data(contentsOf: genericDir.appendingPathComponent(name + ".json"))
    let actual = renderCase(try JSONDecoder().decode(AXGenericCase.self, from: data))
    let expectedURL = genericDir.appendingPathComponent(name + ".expected.txt")
    guard let expected = try? String(contentsOf: expectedURL, encoding: .utf8) else {
        // New hand-reviewed case: leave the render next to it for review, then rename to .expected.txt.
        try actual.write(to: genericDir.appendingPathComponent(name + ".actual.txt"), atomically: true, encoding: .utf8)
        Issue.record("\(name): no .expected.txt; wrote .actual.txt for review")
        return
    }
    if actual != expected {
        let a = actual.components(separatedBy: "\n"), e = expected.components(separatedBy: "\n")
        let i = (0..<min(a.count, e.count)).first { a[$0] != e[$0] } ?? min(a.count, e.count)
        Issue.record("\(name): first difference at line \(i + 1)\n  expected: \(i < e.count ? e[i] : "<eof>")\n  actual:   \(i < a.count ? a[i] : "<eof>")")
    }
}

@Test func removedRanges() {
    #expect(AXRender.ranges([1, 2, 3, 5, 7, 8]) == "1-3, 5, 7-8")
}

// MARK: Web text as Markdown (AXWebText), busy indicators, Stage Manager

@Test func webTextMarkdown() {
    typealias R = AXWebText.Run
    #expect(AXWebText.markdown([R(text: "Hello "), R(text: "the docs", url: "https://www.example.com/docs"), R(text: " and more.")])
            == "Hello [the docs](example.com/docs) and more.")
    #expect(AXWebText.markdown([R(checked: true), R(text: " Done")]) == "checklist item, completed Done")
    #expect(AXWebText.markdown([R(checked: false), R(text: " Todo")]) == "checklist item Todo")
    #expect(AXWebText.markdown([R(text: "a\nb", quoteLevel: 2), R(text: " c", quoteLevel: 2)]) == "> > a\n> > b c")
    #expect(AXWebText.details(summary: "More") == "<details><summary>More</summary>(collapsed content is hidden)</details>")
}

@Test func webTextRewrite() {
    func node(_ key: String, _ role: String, value: String? = nil, title: String? = nil, url: String? = nil, _ kids: [AXNode]? = nil) -> AXNode {
        var n = AXNode(key: key, role: role)
        n.value = value.map { .string($0) }; n.title = title; n.url = url; n.children = kids
        return n
    }
    // A paragraph with an inline link collapses into one text line keyed by the paragraph.
    var p = node("p", "AXGroup", [node("t1", "AXStaticText", value: "Hello "),
                                   node("a", "AXLink", title: "docs", url: "https://x.com/d", [node("t2", "AXStaticText", value: "docs")]),
                                   node("t3", "AXStaticText", value: " now.")])
    AXWebText.rewrite(&p, quoteLevels: ["t1": 1, "t3": 1])
    #expect(p.key == "p" && p.children?.count == 1 && p.children?[0].value == .string("> Hello [docs](x.com/d) now."))
    // ...and renders as one text line; two collapsed list items stay two lines.
    var item2 = node("li2", "AXGroup", value: "Todo", [node("c2", "AXCheckBox"), node("t4", "AXStaticText", value: " Todo")])
    item2.children?[0].value = .int(0)
    AXWebText.rewrite(&item2, quoteLevels: [:])
    var lineage = AXLineage()
    #expect(lineage.render(node("list", "AXList", [p, item2]), mode: .full).text
            == "0 AXList\n\t1 text > Hello [docs](x.com/d) now.\n\t2 text checklist item Todo\n")
    // A lone link stays an element; quoted text gets its prefix from the parent.
    var nav = node("n", "AXGroup", [node("a", "AXLink", title: "Home", url: "https://x.com")])
    AXWebText.rewrite(&nav, quoteLevels: [:])
    #expect(nav.children?.map(\.role) == ["AXLink"])
    var quote = node("b", "AXGroup", [node("q", "AXStaticText", value: "Quote"), node("btn", "AXButton", title: "Go")])
    AXWebText.rewrite(&quote, quoteLevels: ["q": 2])
    #expect(quote.children?[0].value == .string("> > Quote") && quote.children?.count == 2)
    // A collapsed <summary>.
    var s = node("s", "AXDisclosureTriangle", title: "More info", [node("st", "AXStaticText", value: "More info")])
    s.value = .int(0)
    AXWebText.rewrite(&s, quoteLevels: [:])
    #expect(s.title == "<details><summary>More info</summary>(collapsed content is hidden)</details>" && s.children == nil && s.value == nil)
    // WebKit's Show Menu on text runs is dropped.
    var t = node("x", "AXStaticText", value: "x")
    t.actions = [AXNodeAction(name: "AXShowMenu", description: "Show Menu")]; t.isSelected = false
    AXWebText.rewrite(&t, quoteLevels: [:])
    #expect(t.actions == nil && t.isSelected == nil)
}

@Test func busyIndicators() {
    #expect(AXBusy.isBusy(role: "AXBusyIndicator", value: 1, maxValue: nil, flagged: false))
    #expect(AXBusy.isBusy(role: "AXProgressIndicator", value: nil, maxValue: nil, flagged: false))
    #expect(AXBusy.isBusy(role: "AXProgressIndicator", value: 0.4, maxValue: nil, flagged: false))
    #expect(!AXBusy.isBusy(role: "AXProgressIndicator", value: 1, maxValue: nil, flagged: false))
    #expect(!AXBusy.isBusy(role: "AXProgressIndicator", value: 100, maxValue: 100, flagged: false))
    #expect(AXBusy.isBusy(role: "AXWebArea", value: nil, maxValue: nil, flagged: true))
    #expect(!AXBusy.isBusy(role: "AXButton", value: nil, maxValue: nil, flagged: false))
}

@Test func stageManagerRaiseDecision() {
    #expect(StageManager.needsRaise(enabled: true, windowID: 7, minimized: false, hidden: false, onScreen: [1, 2]))
    #expect(!StageManager.needsRaise(enabled: true, windowID: 7, minimized: false, hidden: false, onScreen: [7]))
    #expect(!StageManager.needsRaise(enabled: true, windowID: 7, minimized: true, hidden: false, onScreen: []))
    #expect(!StageManager.needsRaise(enabled: true, windowID: 7, minimized: false, hidden: true, onScreen: []))
    #expect(!StageManager.needsRaise(enabled: false, windowID: 7, minimized: false, hidden: false, onScreen: []))
}

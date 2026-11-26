import AppKit
import ApplicationServices
import TCUPerception
import TCUProtocol
import Testing
@testable import TCUActions

/// Live background-input test against TextEdit (see LIVE.md). Opt-in: `TCU_LIVE=1`.
/// Skips (passes with a message) when TextEdit is already running — it never touches the user's documents —
/// or when this process lacks Accessibility permission.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TCU_LIVE"] == "1"))
struct ActionsLiveTextEdit {
    @Test func backgroundActions() async throws {
        guard AXIsProcessTrusted() else {
            print("SKIP: grant Accessibility to the app running `swift test` (System Settings > Privacy & Security > Accessibility)")
            return
        }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty else {
            print("SKIP: TextEdit is already running; quit it so the test can use its own document")
            return
        }
        let doc = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-live-\(getpid()).rtf")
        let body = NSAttributedString(string: (1...150).map { "line \($0) of the tcu live test" }.joined(separator: "\n"),
                                      attributes: [.font: NSFont(name: "Helvetica", size: 13)!])
        try body.rtf(from: NSRange(location: 0, length: body.length))!.write(to: doc)

        let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let cursorBefore = CGEvent(source: nil)!.location
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        cfg.arguments = ["-ApplePersistenceIgnoreState", "YES", "-CorrectSpellingAutomatically", "NO"]
        let te = try await NSWorkspace.shared.open([doc], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                                   configuration: cfg)
        defer { te.forceTerminate(); try? FileManager.default.removeItem(at: doc) }
        let pid = te.processIdentifier
        let app = ResolvedApp(pid: pid, bundleIdentifier: "com.apple.TextEdit", appPath: "/System/Applications/TextEdit.app",
                              displayName: "TextEdit")

        var window: AXUIElement?
        for _ in 0..<100 where window == nil {
            window = AX.window(of: pid)
            if window == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        let win = try #require(window)
        let textArea = try #require(find(win, role: kAXTextAreaRole))
        let scrollArea = try #require(find(win, role: kAXScrollAreaRole))
        let elements = [1: textArea, 2: scrollArea, 3: win]
        nonisolated(unsafe) let table = elements
        Actions.resolveElement = { id, _ in
            guard let e = table[id] else { throw ServiceError(.invalidRequest, "\(id) is an invalid element ID") }
            return UncheckedElement(element: e)
        }
        func value() -> String { (AX.attr(textArea, kAXValueAttribute) as String?) ?? "" }
        func selection() -> CFRange {
            var r = CFRange()
            if let v: AXValue = AX.attr(textArea, kAXSelectedTextRangeAttribute) { AXValueGetValue(v, .cfRange, &r) }
            return r
        }
        let winFrame = try #require(AX.frame(win)), taFrame = try #require(AX.frame(textArea))
        func pixel(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: taFrame.minX - winFrame.minX + x, y: taFrame.minY - winFrame.minY + y) }

        // Click by coordinate near the start of line 2, then type Unicode.
        try await Actions.perform(.click(at: .coordinate(pixel(200, 24)), mouseButton: 0, clickCount: 1, duration: nil, key: nil), app: app)
        let caret = selection().location
        #expect(caret > 20 && caret < 70, "click should put the caret on line 2, got \(caret)")
        try await Actions.perform(.type("héllo tcu ✓"), app: app)
        try await Task.sleep(nanoseconds: 300_000_000)
        try await Actions.perform(.type(" abc oo xyz o"), app: app)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(value().contains("héllo tcu ✓"))

        // super+a selects everything.
        try await Actions.perform(.pressKey("super+a", duration: nil), app: app)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(selection().length == (value() as NSString).length)

        // selectText with prefix, caret after.
        try await Actions.perform(.selectText(elementID: "1", text: "tcu", prefix: "héllo ", suffix: nil, selection: .cursorAfter), app: app)
        let at = (value() as NSString).range(of: "héllo tcu").location + 9
        #expect(selection().location == at && selection().length == 0)

        // Paste Markdown: **bold** lands bold, and the pasteboard is restored.
        let pb = NSPasteboard.general
        let pbBefore = pb.changeCount
        let userClipboard = Paste.snapshot(pb)
        defer { if pb.changeCount != pbBefore { pb.clearContents(); pb.writeObjects(userClipboard) } }
        let userTypes = pb.types ?? []
        try await Actions.perform(.paste(text: "**bold**", format: .md), app: app)
        try await Task.sleep(nanoseconds: 300_000_000)
        let boldAt = (value() as NSString).range(of: "héllo tcubold").location
        #expect(boldAt != NSNotFound, "paste result: \(value().prefix(80))")
        if boldAt != NSNotFound {
            #expect(fontName(textArea, at: boldAt + 9)?.contains("Bold") == true, "font: \(fontName(textArea, at: boldAt + 9) ?? "nil")")
        }
        #expect(pb.types ?? [] == userTypes, "clipboard restored")
        #expect(pb.string(forType: .string) != "bold")

        // Scroll one page down by element (scroll area); the visible range moves.
        let visibleBefore = visibleRange(textArea)
        try await Actions.perform(.scroll(at: .elementID("2"), direction: .down, pages: 1), app: app)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(visibleRange(textArea).location > visibleBefore.location, "\(visibleBefore) → \(visibleRange(textArea))")
        await #expect(throws: ServiceError(.invalidRequest, "pages must be greater than 0")) {
            try await Actions.perform(.scroll(at: .elementID("2"), direction: .down, pages: 0), app: app)
        }

        // Drag a selection inside the visible text.
        try await Actions.perform(.drag(from: pixel(10, 40), to: pixel(160, 40)), app: app)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(selection().length > 5, "drag selected \(selection().length) chars")

        // setValue on the text area.
        try await Actions.perform(.setValue(elementID: "1", value: "set by tcu\nsecond line"), app: app)
        #expect(value() == "set by tcu\nsecond line")

        // Secondary actions: a listed one works, an unknown one gives the exact error.
        let secondary = AX.actions(win).filter { $0 != kAXPressAction }
        if let raise = secondary.first(where: { $0 == kAXRaiseAction }) {
            try await Actions.perform(.performSecondaryAction(elementID: "3", action: AX.actionDescription(win, raise) ?? "Raise"), app: app)
        }
        await #expect(throws: ServiceError(.invalidRequest, "Bogus is not a valid secondary action for 3")) {
            try await Actions.perform(.performSecondaryAction(elementID: "3", action: "Bogus"), app: app)
        }
        await #expect(throws: ServiceError(.invalidRequest, "Cannot set a value for an element that is not settable")) {
            try await Actions.perform(.setValue(elementID: "3", value: "x"), app: app)
        }

        // The user's frontmost app and the hardware cursor never changed.
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(NSWorkspace.shared.frontmostApplication?.processIdentifier == frontBefore)
        #expect(CGEvent(source: nil)!.location == cursorBefore)
    }
}

private func find(_ e: AXUIElement, role: String, depth: Int = 0) -> AXUIElement? {
    if (AX.attr(e, kAXRoleAttribute) as String?) == role { return e }
    guard depth < 8 else { return nil }
    for c in (AX.attr(e, kAXChildrenAttribute) as [AXUIElement]?) ?? [] {
        if let f = find(c, role: role, depth: depth + 1) { return f }
    }
    return nil
}

private func visibleRange(_ e: AXUIElement) -> CFRange {
    var r = CFRange()
    if let v: AXValue = AX.attr(e, kAXVisibleCharacterRangeAttribute) { AXValueGetValue(v, .cfRange, &r) }
    return r
}

private func fontName(_ e: AXUIElement, at index: Int) -> String? {
    var range = CFRange(location: index, length: 1)
    var out: CFTypeRef?
    guard AXUIElementCopyParameterizedAttributeValue(e, kAXAttributedStringForRangeParameterizedAttribute as CFString,
                                                     AXValueCreate(.cfRange, &range)!, &out) == .success,
          let s = out as? NSAttributedString, s.length > 0 else { return nil }
    let font = s.attribute(NSAttributedString.Key("AXFont"), at: 0, effectiveRange: nil) as? [String: Any]
    return font?["AXFontName"] as? String
}

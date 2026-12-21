import CoreGraphics
import Foundation
import TCUProtocol
import Testing
@testable import TCUActions

// MARK: Chord parser

private let usMap: CharMap = ["a": (0, []), "c": (8, []), "v": (9, []), "=": (24, []), "+": (24, .maskShift), "A": (0, .maskShift)]

@Test func chordSuperC() throws {
    let keys = try Keys.parse("super+c", charMap: usMap)
    #expect(keys == [KeyPress(keyCode: 55, flags: .maskCommand, string: nil, isModifier: true),
                     KeyPress(keyCode: 8, flags: [], string: "c")])
}

@Test func chordKeypadAndNamed() throws {
    #expect(try Keys.parse("KP_0", charMap: usMap) == [KeyPress(keyCode: 82, flags: [], string: "0")])
    let st = try Keys.parse("shift+Tab", charMap: usMap)
    #expect(st.map(\.keyCode) == [56, 48])
    #expect(st[0].isModifier && st[0].flags == .maskShift)
    #expect(try Keys.parse("Return", charMap: usMap)[0].keyCode == 36)
    #expect(try Keys.parse("F12", charMap: usMap)[0].keyCode == 111)
}

@Test func chordPlusAndLiterals() throws {
    #expect(try Keys.parse("plus", charMap: usMap) == [KeyPress(keyCode: 24, flags: .maskShift, string: "+")])
    #expect(try Keys.parse("ctrl++", charMap: usMap).map(\.keyCode) == [59, 24])
    #expect(try Keys.parse("+", charMap: usMap).map(\.keyCode) == [24])
    #expect(try Keys.parse("A", charMap: usMap) == [KeyPress(keyCode: 0, flags: .maskShift, string: "A")])
}

@Test func chordUnknownKey() {
    #expect(throws: ServiceError(.invalidRequest, "Unknown key: x")) { try Keys.parse("x", charMap: [:]) }
    #expect(throws: ServiceError(.invalidRequest, "Unknown key: NotAKey")) { try Keys.parse("cmd+NotAKey", charMap: usMap) }
}

@MainActor @Test func liveLayoutMapCoversBasics() throws {
    let map = Keys.currentLayoutMap()
    // Every layout types digits and space; Latin layouts type 'a'.
    #expect(map[" "] != nil)
    #expect(map["1"] != nil)
    #expect(try Keys.parse("super+a", charMap: map).count == 2)
}

// MARK: Scroll formula

@Test func scrollDeltas() {
    let size = CGSize(width: 300, height: 400)
    #expect(Synth.scrollDelta(direction: "down", pages: 1.5, size: size) == (0, -600))
    #expect(Synth.scrollDelta(direction: "up", pages: 1, size: size) == (0, 400))
    #expect(Synth.scrollDelta(direction: "left", pages: 1, size: size) == (-300, 0))
    #expect(Synth.scrollDelta(direction: "right", pages: 0.5, size: size) == (150, 0))
    // Small targets scroll at least 100 px per page.
    #expect(Synth.scrollDelta(direction: "up", pages: 1, size: CGSize(width: 10, height: 50)) == (0, 100))
}

// MARK: Coordinates

@Test func coordinateConversion() {
    let frame = CGRect(x: 100, y: 200, width: 400, height: 300)
    #expect(Synth.screenPoint(pixel: CGPoint(x: 10, y: 20), frame: frame, scale: 1) == CGPoint(x: 110, y: 220))
    #expect(Synth.screenPoint(pixel: CGPoint(x: 10, y: 20), frame: frame, scale: 2) == CGPoint(x: 105, y: 210))
    #expect(Synth.windowLocal(CGPoint(x: 110, y: 230), frame: frame) == CGPoint(x: 10, y: 30))
    #expect(Synth.windowLocal(CGPoint(x: 110, y: 230), frame: frame, flipped: true) == CGPoint(x: 10, y: 270))
}

// MARK: Markdown → HTML (paste)

@Test func markdownToHTML() {
    #expect(Paste.markdownToHTML("**bold**") == "<p><strong>bold</strong></p>")
    #expect(Paste.markdownToHTML("# Title\n\nsome *em* and `a<b`") ==
        "<h1>Title</h1>\n<p>some <em>em</em> and <code>a&lt;b</code></p>")
    #expect(Paste.markdownToHTML("- one\n- two\n\n1. x") == "<ul><li>one</li><li>two</li></ul>\n<ol><li>x</li></ol>")
    #expect(Paste.markdownToHTML("[tcu](https://example.com) ~~old~~ snake_case_name") ==
        "<p><a href=\"https://example.com\">tcu</a> <del>old</del> snake_case_name</p>")
    #expect(Paste.markdownToHTML("```\n<x>\n```") == "<pre><code>&lt;x&gt;</code></pre>")
    #expect(Paste.markdownToHTML("> quoted") == "<blockquote><p>quoted</p></blockquote>")
}

// MARK: selectText search

@Test func findTextWithContext() {
    let v = "total: 1, total: 2, total: 3"
    #expect(findText("total", in: v, prefix: nil, suffix: nil) == NSRange(location: 0, length: 5))
    #expect(findText("total", in: v, prefix: ", ", suffix: ": 3") == NSRange(location: 20, length: 5))
    #expect(findText("missing", in: v, prefix: nil, suffix: nil) == nil)
    #expect(findText("✓", in: "a ✓ b", prefix: nil, suffix: nil) == NSRange(location: 2, length: 1))
}

@MainActor @Test func richPasteItemsFromWebKit() throws {
    let items = Paste.items(text: "**bold** text", format: "md")
    let types = items.flatMap(\.types)
    #expect(types.contains(.rtf) || types.contains(.html))
    #expect(items.first?.string(forType: .string)?.contains("bold text") == true)
}

@Test func activationFallbackOnlyWhenTypingWasClearlyIgnored() {
    let a = TextProbe(count: 10, selection: NSRange(location: 3, length: 0))
    let typed = TextProbe(count: 13, selection: NSRange(location: 6, length: 0))
    let ignored = ActivationFallback.typingIgnored
    #expect(ignored("abc", a, a, true))                       // readable, unchanged, still focused → fall back
    #expect(!ignored("abc", a, typed, true))                  // the app took the keys (TextEdit path)
    #expect(!ignored("abc", a, TextProbe(count: 10), true))   // selection became unreadable: ambiguous
    #expect(!ignored("abc", a, nil, true))                    // element unreadable afterwards
    #expect(!ignored("abc", nil, nil, true))                  // nothing readable before
    #expect(!ignored("abc", a, a, false))                     // focus moved: input went somewhere
    #expect(!ignored("", a, a, true))                         // nothing typed
    #expect(!ignored("hi\n", a, a, true))                     // Return may submit without changing the text
    #expect(!ignored("a\tb", a, a, true))
    let v = TextProbe(value: "x")
    #expect(ignored("é✓", v, v, true))                        // value-only probe still counts
}

@Test func postClickObservationRequiresSameLiveSession() async throws {
    let app = ResolvedApp(pid: 123, bundleIdentifier: "test.app", appPath: "/Test.app", displayName: "Test")
    let ctx = RequestContext(senderPID: 42, turn: TurnMetadata(sessionID: "s", turnID: "t"), app: app)
    let click = ComputerUseIPCAction.click(at: .elementID("1"), mouseButton: 0, clickCount: 1, duration: nil, key: nil)
    let router = RequestRouter()
    router.gate = { type, _, context in
        #expect(type == ComputerUseIPCAppPerformActionRequest.typeName)
        #expect(context.turn == ctx.turn)
        throw ServiceError(.userStoppedSession, "Stopped")
    }
    var request = ComputerUseIPCAppPerformActionRequest(app: app.appPath, action: click)
    let plain = await TCUActionsModule.result(after: request, app: app, context: ctx, router: router)
    #expect(plain.snapshot == nil && plain.observationError == nil)
    request.observe = .ax
    let denied = await TCUActionsModule.result(after: request, app: app, context: ctx, router: router)
    #expect(denied.app == app.ipcApp)
    #expect(denied.snapshot == nil)
    #expect(denied.observationError == "Stopped")
    router.gate = { _, _, context in
        var changed = context
        changed.app?.pid = 124
        return changed
    }
    request.observe = .both
    let stale = await TCUActionsModule.result(after: request, app: app, context: ctx, router: router)
    #expect(stale.snapshot == nil)
    #expect(stale.observationError == "Target changed")
}

import AppKit
import ApplicationServices
import Foundation
import Testing
import TCUProtocol
@testable import TCUPerception

/// Live checks against a TextEdit document this test opens itself (never the user's TextEdit).
/// Run with `TCU_LIVE=1`; needs Accessibility + Screen Recording for the process running the tests.
enum Live {
    static var skipReason: String? {
        if ProcessInfo.processInfo.environment["TCU_LIVE"] != "1" { return "set TCU_LIVE=1 to run live AX tests" }
        if !AXIsProcessTrusted() { return "Accessibility permission missing for the test runner" }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty {
            return "TextEdit is already running; not touching the user's documents"
        }
        return nil
    }
}

@Suite(.serialized) struct LiveTextEditTests {
    @Test(.enabled(if: Live.skipReason == nil, "TCU_LIVE=1, Accessibility granted, TextEdit not running"))
    func getSnapshotOnBackgroundTextEdit() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-perception-\(UUID().uuidString).txt")
        try "hello perception\n".write(to: file, atomically: true, encoding: .utf8)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let running = try await NSWorkspace.shared.open([file], withApplicationAt: textEdit, configuration: config)
        defer { running.terminate(); try? FileManager.default.removeItem(at: file) }
        let app = ResolvedApp(pid: running.processIdentifier, bundleIdentifier: "com.apple.TextEdit",
                              appPath: textEdit.path, displayName: "TextEdit")
        for _ in 0..<100 where AX.keyWindow(pid: app.pid).flatMap(AX.windowID) == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        try #require(AX.keyWindow(pid: app.pid) != nil, "TextEdit window did not appear")

        let store = AXSnapshotStore.shared
        let first = await store.observe(app, full: false)
        if ProcessInfo.processInfo.environment["TCU_LIVE_PRINT"] == "1" { print(first.text, first.screenshot ?? "no shot") }
        #expect(first.text.hasPrefix("Computer Use state (CUA App Version: "))
        #expect(first.text.contains(" text entry area "))
        #expect(first.text.contains("hello perception"))
        #expect(!NSRunningApplication(processIdentifier: app.pid)!.isActive, "TextEdit must stay in the background")

        // CopyHierarchy prefetch and the recursive walk render the same tree.
        var fast = AXCapturer(pid: app.pid), slow = AXCapturer(pid: app.pid)
        fast.prefetch = true; slow.prefetch = false
        let fastRoot = fast.capture().root, slowRoot = slow.capture().root
        var l1 = AXLineage(), l2 = AXLineage()
        #expect(l1.render(fastRoot, mode: .full).text == l2.render(slowRoot, mode: .full).text)
        #expect(SPI.axCopyHierarchy == nil || fast.prefetchHits > 0, "CopyHierarchy result was not used")

        // Screenshot: PNG pixel size equals the window size in points (nominal resolution).
        let url = try #require(first.screenshot, "no screenshot (Screen Recording permission?)")
        let image = try #require(NSImage(contentsOf: url)?.representations.first)
        let window = try #require(await store.window(of: app))
        #expect(image.pixelsWide == Int(window.frame.width) && image.pixelsHigh == Int(window.frame.height))
        #expect(window.scale == 1)

        // Unchanged second observation: a small tree is sent in full, a large one as the sentinel.
        let second = await store.observe(app, full: false)
        if ProcessInfo.processInfo.environment["TCU_LIVE_PRINT"] == "1" { print(second.text) }
        let body = second.text.components(separatedBy: "\n").dropFirst(2).joined(separator: "\n")
        let firstBody = first.text.components(separatedBy: "\n").dropFirst(2).joined(separator: "\n")
        if firstBody.utf8.count > 1050 + 70 {
            #expect(body.hasPrefix("There has been no change in the accessibility tree for "))
        } else {
            #expect(body == firstBody)
        }

        // Element lookup: the text area resolves live; unknown ids fail with the standard message.
        let line = try #require(first.text.components(separatedBy: "\n").first { $0.contains(" text entry area ") })
        let id = try #require(Int(line.trimmingCharacters(in: .whitespaces).prefix { $0.isNumber }))
        #expect(try await store.role(of: id, in: app) == "AXTextArea")
        await #expect(throws: ServiceError(.invalidRequest, "99999 is an invalid element ID")) {
            _ = try await store.role(of: 99999, in: app)
        }

        // Through the router: the registered handler encodes a ComputerUseIPCSnapshotResult.
        let router = RequestRouter()
        TCUPerceptionModule.register(into: router)
        let data = try await router.handle(typeName: "ComputerUseIPCAppGetSnapshotRequest",
                                           request: try JSONEncoder().encode(ComputerUseIPCAppGetSnapshotRequest(app: "TextEdit", disableDiff: true)),
                                           context: RequestContext(senderPID: getpid(), app: app))
        let result = try JSONDecoder().decode(ComputerUseIPCSnapshotResult.self, from: data)
        #expect(result.app.pid == app.pid && result.snapshot.text.contains(" text entry area "))
        #expect(result.snapshot.screenshot?.mimeType == "image/png")

        // Occluded: cover the window with our own opaque red panel; the capture still shows TextEdit.
        let cover = await MainActor.run { () -> NSWindow in
            _ = NSApplication.shared
            let screenH = NSScreen.screens[0].frame.height
            let f = window.frame
            let w = NSWindow(contentRect: NSRect(x: f.minX, y: screenH - f.maxY, width: f.width, height: f.height),
                             styleMask: .borderless, backing: .buffered, defer: false)
            w.backgroundColor = .red
            w.level = .floating
            w.orderFrontRegardless()
            return w
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let covered = await store.observe(app, full: true)
        await MainActor.run { cover.orderOut(nil) }
        let shot = try #require(covered.screenshot.flatMap { NSImage(contentsOf: $0)?.cgImage(forProposedRect: nil, context: nil, hints: nil) })
        #expect(!isMostlyRed(shot), "occluded capture shows the covering window")
    }
}

func isMostlyRed(_ image: CGImage) -> Bool {
    let w = 32, h = 32
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    var red = 0
    for i in stride(from: 0, to: px.count, by: 4) where px[i] > 200 && px[i + 1] < 60 && px[i + 2] < 60 { red += 1 }
    return red > w * h / 2
}

extension AXSnapshotStore {
    func role(of id: Int, in app: ResolvedApp) async throws -> String? {
        AX.attr(try await element(id, in: app), kAXRoleAttribute)
    }
}

/// `TCU_LIVE_PID=<pid> swift test --filter liveProbe`: capture any app both ways (prefetch / recursive), print the
/// render, timings, prefetch hits and whether a busy indicator is visible. Read-only.
@Test(.enabled(if: ProcessInfo.processInfo.environment["TCU_LIVE_PID"] != nil && AXIsProcessTrusted()))
func liveProbe() async {
    let pid = pid_t(ProcessInfo.processInfo.environment["TCU_LIVE_PID"]!)!
    var texts: [String] = []
    for prefetch in [true, false, true, false] {   // twice each: the first run warms the app
        var c = AXCapturer(pid: pid)
        c.prefetch = prefetch
        let t0 = Date()
        let root = c.capture().root
        let dt = Date().timeIntervalSince(t0)
        var lineage = AXLineage()
        texts.append(lineage.render(root, mode: .full).text)
        print("prefetch=\(prefetch) elements=\(c.count) hits=\(c.prefetchHits) ms=\(Int(dt * 1000))")
    }
    print(texts.last!)
    if let w = AX.keyWindow(pid: pid), let wid = AX.windowID(w) {
        print("window \(wid) on screen:", StageManager.onScreenWindowIDs().contains(wid), "stage manager:", StageManager.isEnabled)
    }
    let t0 = Date()
    await AXSnapshotStore.shared.settle(pid, after: nil)
    print("busy:", AXBusy.visible(pid: pid), "settle ms:", Int(Date().timeIntervalSince(t0) * 1000))
    #expect(Set(texts.dropFirst()).count == 1)   // the very first query may still be enabling WebKit AX
}

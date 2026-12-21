import CoreGraphics
import Foundation
import ScreenCaptureKit
import Testing
@testable import TCUPerception
import TCUProtocol

struct LiveMonitorTests {
    private let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
    private let rect = CGRect(x: 5, y: 25, width: 120, height: 20)

    @Test func takeoverIgnoresOnlyOwnTaggedLeftClick() {
        let sender = Int64(getpid())
        #expect(LiveButton.isOwnClick(type: .leftMouseDown, source: sender, userData: 42, tag: 42))
        #expect(!LiveButton.isOwnClick(type: .leftMouseDown, source: 0, userData: 42, tag: 42))
        #expect(!LiveButton.isOwnClick(type: .leftMouseDown, source: sender, userData: 43, tag: 42))
        #expect(!LiveButton.isOwnClick(type: .leftMouseDown, source: sender, userData: 0, tag: 0))
        #expect(!LiveButton.isOwnClick(type: .rightMouseDown, source: sender, userData: 42, tag: 42))
        #expect(!LiveButton.isOwnClick(type: .tapDisabledByTimeout, source: sender, userData: 42, tag: 42))
    }

    @Test func controlsMustBeNamedVisibleAndEnabled() {
        func label(_ role: String, _ value: String?, enabled: Bool = true, position: CGRect? = nil) -> String? {
            LiveControl.label(role: role, title: value, enabled: enabled, rect: position ?? rect, clip: bounds)
        }
        #expect(label("AXButton", "  Continue  ") == "Continue")
        #expect(label("AXButton", "Continue", enabled: false) == nil)
        #expect(label("AXButton", "Continue", position: rect.offsetBy(dx: 780, dy: 0)) == nil)
        #expect(label("AXButton", "Continue", position: .zero) == nil)
        #expect(label("AXButton", nil) == nil)
        #expect(label("AXButton", "Next\nCancel") == nil)
        #expect(label("AXTextField", "private") == nil)
        #expect(label("AXSecureTextField", "private") == nil)
        #expect(label("AXStaticText", "private") == nil)
    }

    @Test func fingerprintTracksWindowProcessGeometryStateAndPicture() throws {
        func state(started: UInt64 = 17, window: UInt32 = 66, title: String = "Continue", selected: Bool = false,
                   offset: CGFloat = 0, picture: String? = nil) throws -> String {
            let scope = LiveScope(pid: 9, started: started, windowID: window)
            let control = LiveControl(role: "AXButton", label: title, rect: rect.offsetBy(dx: offset, dy: 0),
                                      selected: selected, expanded: nil)
            return try LiveState(scope: scope, bounds: bounds, controls: [control], picture: picture).fingerprint()
        }
        let original = try state()
        #expect(try state() == original)
        #expect(try state(started: 18) != original)
        #expect(try state(window: 65) != original)
        #expect(try state(title: "Cancel") != original)
        #expect(try state(selected: true) != original)
        #expect(try state(offset: 5) != original)
        #expect(try state(picture: "new pixels") != original)
    }

    @Test func freshTicketRequiredEvenWhenFingerprintRepeats() {
        let now = ContinuousClock.now, stamp = Date()
        let t = LiveTicket(fingerprint: "a", notification: stamp, issued: now)
        let next = LiveTicket(fingerprint: "a", notification: stamp, issued: now)
        #expect(t.valid(t.revision, notification: stamp, now: now + .milliseconds(2999)))
        #expect(!t.valid(t.revision, notification: stamp, now: now + .seconds(3)))
        #expect(!t.valid(t.revision, notification: stamp.addingTimeInterval(0.1), now: now))
        #expect(!next.valid(t.revision, notification: stamp, now: now))
    }

    @Test func monitorFailsClosedWithoutALiveWindow() async throws {
        let monitor = LiveMonitor()
        await #expect(throws: ServiceError.self) { try await monitor.observe(pid: -1, includeImage: false) }
        await monitor.stop()
        await monitor.stop()
        #expect(try await monitor.changed(revision: "old"))
        await #expect(throws: ServiceError.self) { try await monitor.press(index: 0, revision: "old") }
    }
}

/// Exercise real AppKit, ScreenCaptureKit and AX without touching any existing windows.
/// The fixture runs out of process so its accessibility server can service synchronous requests.
@Test(.enabled(if: ProcessInfo.processInfo.environment["TCU_LIVE_MONITOR"] == "1"))
func testLiveMonitorAppKitFixture() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = folder.appendingPathComponent("main.swift")
    let program = folder.appendingPathComponent("Fixture")
    try """
    import AppKit
    @MainActor final class Handler: NSObject {
        @objc func toggle(_ sender: NSButton) {
            sender.title = sender.title == "Continue" ? "Finished" : "Continue"
        }
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let handler = Handler()
    let window = NSWindow(contentRect: CGRect(x: 52, y: 50, width: 280, height: 150),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.title = "Other Mouse live test"
    for (i, name) in ["Continue", "Disabled"].enumerated() {
        let button = NSButton(title: name, target: handler, action: #selector(Handler.toggle(_:)))
        button.frame = CGRect(x: 15, y: 25 + 40*i, width: 140, height: 35)
        button.isEnabled = i == 0
        window.contentView!.addSubview(button)
    }
    window.orderBack(nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + 15) { exit(0) }
    app.run()
    """.write(to: source, atomically: true, encoding: .utf8)
    let compiler = try Process.run(URL(fileURLWithPath: "/usr/bin/swiftc"),
                                   arguments: ["-swift-version", "6", source.path, "-o", program.path])
    compiler.waitUntilExit()
    try #require(compiler.terminationStatus == 0)
    let fixture = try Process.run(program, arguments: [])
    defer { if fixture.isRunning { fixture.terminate() } }
    let monitor = LiveMonitor()
    do {
        let pid = fixture.processIdentifier
        // AX registers the new window before WindowServer makes it shareable.
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let (scope, _, _) = try? LiveScope.current(pid) {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                if content.windows.contains(where: { $0.owningApplication?.processID == pid && $0.windowID == scope.windowID }) {
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        // Simulate a failed fast dispatch. An AX fallback after dispatch would toggle the button.
        let failed = ServiceError(.accessibilityError, "Injected dispatch error")
        let fast = LiveMonitor(fastButton: { target in
            #expect(target.pid == pid)
            #expect(target.bounds.contains(target.point))
            #expect(target.tag != 0)
            throw failed
        })
        let button = try await fast.observe(pid: pid, includeImage: false)
        await #expect(throws: failed) {
            try await fast.press(index: 0, revision: button.revision)
        }
        #expect(try await fast.changed(revision: button.revision))
        await fast.stop()
        let ax = try await monitor.observe(pid: pid, includeImage: false)
        #expect(ax.options == ["Continue"])
        #expect(ax.image == nil)
        let frame = try await monitor.observe(pid: pid, includeImage: true)
        #expect(frame.options == ax.options)
        #expect(frame.image?.hasPrefix("/9j/") == true)
        #expect(try await monitor.changed(revision: ax.revision))
        #expect(try await !monitor.changed(revision: frame.revision))
        await #expect(throws: ServiceError.self) {
            try await monitor.press(index: 0, revision: frame.revision, allowed: { false })
        }
        #expect(try await monitor.changed(revision: frame.revision))
        let active = try await monitor.observe(pid: pid, includeImage: true)
        try await monitor.press(index: 0, revision: active.revision)
        await #expect(throws: ServiceError.self) {
            try await monitor.press(index: 0, revision: active.revision)
        }
        try await Task.sleep(for: .milliseconds(250))
        let result = try await monitor.observe(pid: pid, includeImage: true)
        #expect(result.options == ["Finished"])
        #expect(active.image != result.image)
        // Deliver only to this isolated fixture. Do not move the system cursor or activate apps.
        for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(CGEvent(mouseEventSource: nil, mouseType: kind,
                                             mouseCursorPosition: CGPoint(x: 1, y: 1), mouseButton: .left))
            event.postToPid(pid)
        }
        try await Task.sleep(for: .milliseconds(250))
        do {
            _ = try await monitor.changed(revision: result.revision)
            Issue.record("Expected click takeover")
        } catch let error as ServiceError {
            #expect(error.code == .userStoppedSession)
        }
        await monitor.stop()
        #expect(try await monitor.changed(revision: result.revision))
    } catch {
        await monitor.stop()
        throw error
    }
}

@Test func liveDisplayClipsToWindowAcrossUnequalScales() throws {
    let window = CGRect(x: -100, y: 50, width: 400, height: 200)
    let left = try #require(LiveDisplay(id: 1, window: window,
        display: CGRect(x: -800, y: 0, width: 800, height: 600), scale: 1))
    let right = try #require(LiveDisplay(id: 2, window: window,
        display: CGRect(x: 0, y: 0, width: 800, height: 600), scale: 2))
    #expect(left.x == 0 && left.width == 0.25)
    #expect(right.x == 0.25 && right.width == 0.75 && right.scale == 2)
    #expect(LiveDisplay(id: 3, window: window, display: CGRect(x: 300, y: 0, width: 20, height: 100), scale: 1) == nil)
}

import AppKit
import Foundation
@testable import TCUPolicy
import TCUProtocol
import Testing
@testable import TCUExtras

private let ipcDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("testdata/ipc")

private func roundTrips<T: Codable>(_ type: T.Type, _ value: Any) throws -> Bool {
    let decoded = try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: value))
    let again = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded))
    return NSDictionary(dictionary: ["v": again]).isEqual(to: ["v": value])
}

@Test func appshotFixturesRoundTrip() throws {
    let files = try FileManager.default.contentsOfDirectory(atPath: ipcDir.path).filter {
        $0.hasPrefix("ComputerUseIPCAppStartCaptureRequest") || $0.hasPrefix("ComputerUseIPCAppNextCaptureUpdateRequest")
    }
    #expect(files.count == 4)
    for file in files {
        let f = try JSONSerialization.jsonObject(with: Data(contentsOf: ipcDir.appendingPathComponent(file))) as! [String: Any]
        if file.hasPrefix("ComputerUseIPCAppStartCaptureRequest") {
            #expect(try roundTrips(ComputerUseIPCAppStartCaptureRequest.self, f["request"]!), "\(file)")
            #expect(try roundTrips(ComputerUseIPCAppStartCaptureResponse.self, f["response"]!), "\(file)")
        } else {
            #expect(try roundTrips(ComputerUseIPCAppNextCaptureUpdateRequest.self, f["request"]!), "\(file)")
            #expect(try roundTrips(ComputerUseIPCCaptureUpdate.self, f["response"]!), "\(file)")
        }
    }
}

@Test func handlersRegisterUnderWireNames() {
    let router = RequestRouter()
    ExtrasAppshot.register(into: router)
    #expect(router.registeredTypeNames == ["ComputerUseIPCAppNextCaptureUpdateRequest", "ComputerUseIPCAppStartCaptureRequest"])
}

@Test func requestIDsCannotEscapeTheAppshotsFolder() {
    #expect(Appshot.isValidRequestID("6F1C2A1E-0B7D-4C55-9E54-1A3F0C9B2D11"))
    #expect(Appshot.isValidRequestID("appshot_1"))
    for bad in ["", "../x", "a/b", ".", "a b", String(repeating: "a", count: 129), "é"] { #expect(!Appshot.isValidRequestID(bad), "\(bad)") }
}

@Test func grantStates() {
    #expect(Appshot.grantState(.init(accessibility: true, screenRecording: true)) == .bothGranted)
    #expect(Appshot.grantState(.init(accessibility: false, screenRecording: true)) == .screenRecordingGranted)
    #expect(Appshot.grantState(.init(accessibility: true, screenRecording: false)) == .accessibilityGranted)
    #expect(Appshot.grantState(.init(accessibility: false, screenRecording: false)) == .noneGranted)
}

@Test func bothCommandKeysAloneAreTheChord() {
    let cmd = CGEventFlags.maskCommand.rawValue
    #expect(AppshotHotkey.isChord(cmd | 0x08 | 0x10))
    #expect(!AppshotHotkey.isChord(cmd | 0x08))
    #expect(!AppshotHotkey.isChord(cmd | 0x10))
    #expect(!AppshotHotkey.isChord(cmd | 0x08 | 0x10 | CGEventFlags.maskShift.rawValue))
}

@Test func updatesStreamInOrderThenTheRequestIsForgotten() async throws {
    let updates = AppshotUpdates()
    let app = ComputerUseIPCApp(pid: 1, bundleIdentifier: "com.apple.TextEdit", appPath: nil)
    await updates.open("r1")
    Task {
        try await Task.sleep(nanoseconds: 100_000_000)   // the poll waits for it
        await updates.push(.init(.metadata, app: app), for: "r1")
        await updates.push(.init(.axText, app: app, text: "t"), for: "r1")
        await updates.push(.init(.completed, app: app), for: "r1")
    }
    #expect(try await updates.next("r1", timeout: 5).type == .metadata)
    #expect(try await updates.next("r1", timeout: 5).text == "t")
    #expect(try await updates.next("r1", timeout: 5).type == .completed)
    await #expect(throws: ServiceError.self) { try await updates.next("r1", timeout: 1) }

    await updates.open("r2")
    do { _ = try await updates.next("r2", timeout: 0.1); Issue.record("expected a deadline") } catch let e as ServiceError {
        #expect(e.code == .requestDeadlineExceeded)
    }
}

@Test func blockedTargetsFailWithoutCapturing() async throws {
    let securityAgent = AppTarget(bundleIdentifier: "com.apple.SecurityAgent", appPath: "/nonexistent/SecurityAgent.app",
                                  displayName: "SecurityAgent")
    var got: [ComputerUseIPCCaptureUpdate] = []
    await Appshot.capture(securityAgent, requestID: "blocked-test", animationTarget: nil) { got.append($0) }
    #expect(got.map(\.type) == [.failed])
    #expect(got.first?.failureReason == .blockedByPolicy)
    #expect(!FileManager.default.fileExists(atPath: Appshot.root.appendingPathComponent("blocked-test").path))
}

// MARK: Live acceptance (TCU_LIVE=1): needs Accessibility + Screen Recording for the test runner.

private var liveSkip: String? {
    if ProcessInfo.processInfo.environment["TCU_LIVE"] != "1" { return "set TCU_LIVE=1" }
    if !AXIsProcessTrusted() || !CGPreflightScreenCaptureAccess() { return "Accessibility and Screen Recording needed" }
    if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").isEmpty { return "TextEdit already running" }
    return nil
}

@Test(.enabled(if: liveSkip == nil, "TCU_LIVE=1 with AX + Screen Recording, TextEdit not running"))
func appshotOfTextEditWritesFilesAndCopiesThePath() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-appshot-\(UUID().uuidString).txt")
    try "hello appshot\n".write(to: file, atomically: true, encoding: .utf8)
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false
    let running = try await NSWorkspace.shared.open([file], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                                    configuration: config)
    defer { running.terminate(); try? FileManager.default.removeItem(at: file) }
    for _ in 0..<100 where AppshotAX.snapshot(pid: running.processIdentifier, appName: "TextEdit").windowID == nil {
        try await Task.sleep(nanoseconds: 100_000_000)
    }

    let id = "live-" + UUID().uuidString
    let dir = Appshot.root.appendingPathComponent(id)
    defer { try? FileManager.default.removeItem(at: dir) }
    var got: [ComputerUseIPCCaptureUpdate] = []
    await Appshot.capture(try AppResolver.resolve("TextEdit"), requestID: id, animationTarget: nil) { got.append($0) }

    #expect(got.map(\.type) == [.metadata, .axText, .screenshot, .completed], "\(got.compactMap(\.failureReason))")
    let state = try String(contentsOf: dir.appendingPathComponent("state.txt"), encoding: .utf8)
    if ProcessInfo.processInfo.environment["TCU_LIVE_PRINT"] == "1" { print(state) }
    #expect(state.hasPrefix("Computer Use state (CUA App Version: "))
    #expect(state.contains("hello appshot"))
    let png = try Data(contentsOf: dir.appendingPathComponent("screenshot.png"))
    #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    #expect(NSPasteboard.general.string(forType: .string) == dir.path)
    #expect(!running.isActive, "TextEdit stays in the background")
    try await Task.sleep(nanoseconds: 1_600_000_000)   // let the shrink animation finish on screen
}

import TCUOverlay
import Foundation
import Testing
@testable import TCUPolicy

@Test func liveSettingsPreserveOtherKeys() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(#"{"other":"kept","onDeviceIntelligence":{"future":1}}"#.utf8).write(to: url)
    let value = OnDeviceSettings(enabled: true, apps: ["com.example.First"])
    try value.save(to: url)
    let root = try ConfigFile.read(url)
    #expect(OnDeviceSettings.read(root) == value)
    #expect(root["other"] as? String == "kept")
    #expect((root["onDeviceIntelligence"] as? [String: Any])?["future"] as? Int == 1)
    #expect(!AppPolicy.supportsLive("org.mozilla.firefox"))
    #expect(!AppPolicy.supportsLive("com.google.Chrome"))
}

@MainActor @Test func browsersBeforeDemo() {
    #expect(OnboardingStep(rawValue: 4) == .tryIt)
    #expect(Onboarding.steps(desks: false) == [.welcome, .permissions, .agents, .browsers, .tryIt])
    #expect(OnboardingStep.desks < .browsers && OnboardingStep.browsers < .tryIt)
    let model = OnboardingModel()
    model.step = .browsers
    model.visit(.firefox)
    model.next()
    #expect(model.step == .browsers)
    model.visit(.browser)
    model.back()
    model.next()
    #expect(model.step == .tryIt)
    model.back()
    #expect(model.step == .browsers)
    var closed = false
    model.standalone = true
    model.close = { closed = true }
    model.next()
    #expect(closed)
}

@MainActor @Test func firefoxReconnectIsOptInAndCanBeRevokedOffline() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let config = home.appendingPathComponent(".tcu/config.json")
    #expect(FirefoxReconnect(home: home).profile == nil)
    try ConfigFile.write(["firefoxReconnectProfile": "/test/browser", "other": "kept"], to: config)
    let reconnect = FirefoxReconnect(home: home)
    #expect(reconnect.profile == "/test/browser")
    await reconnect.setEnabled(false)
    #expect(reconnect.profile == nil)
    let root = try ConfigFile.read(config)
    #expect(root["firefoxReconnectProfile"] == nil)
    #expect(root["other"] as? String == "kept")
}

/// Opt-in test against a disposable Firefox profile. The fixture launches Firefox after this watcher starts.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["TCU_TEST_FIREFOX_HOME"] != nil))
func firefoxReconnectOnLaunch() async throws {
    let home = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["TCU_TEST_FIREFOX_HOME"]))
    let reconnect = FirefoxReconnect(home: home)
    try #require(reconnect.profile != nil)
    try #require(!BrowserBridge.firefoxLive(home: home))
    reconnect.start()
    try Data().write(to: home.appendingPathComponent("watcher-ready"))
    for _ in 0..<250 {
        try await Task.sleep(for: .milliseconds(100))
        if reconnect.error != nil { break }
        if !reconnect.busy && BrowserBridge.firefoxLive(home: home) { return }
    }
    Issue.record("Firefox did not reconnect. \(reconnect.error ?? "No launch detected.")")
}

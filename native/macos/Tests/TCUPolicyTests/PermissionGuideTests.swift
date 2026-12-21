import Combine
import Foundation
import Testing
@testable import TCUPolicy

@Test func permissionGuidePaneNames() {
    for (major, minor, title) in [(26, 6, "Accessibility"), (27, 0, "Device Control and Data Access"),
                                  (27, 2, "Device Control and Data Access"), (27, 3, "Accessibility")] {
        let os = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 1)
        #expect(Permission.accessibility.title(on: os) == title)
        #expect(Permission.screenRecording.title(on: os) == "Screen & System Audio Recording")
    }
    #expect(Permission.accessibility.pane.query == "Privacy_Accessibility")
    #expect(Permission.screenRecording.pane.query == "Privacy_ScreenCapture")
}

@Test func permissionGuideUsesFreeEdge() throws {
    let screen = CGRect(x: 0, y: 30, width: 1440, height: 860)
    for (x, y, angle) in [(400, 160, 0), (400, 40, 180), (550, 110, 90), (20, 110, -90)] {
        let window = CGRect(x: x, y: y, width: 760, height: 720)
        let result = try #require(DragToSettings.placement(for: window, screens: [screen]))
        let guide = CGRect(origin: result.origin, size: abs(result.angle) == 90 ? DragToSettings.sideSize : DragToSettings.size)
        #expect(screen.contains(guide))
        #expect(!guide.intersects(window))
        #expect(result.angle == CGFloat(angle))
    }
}

@Test func permissionGuideKeepsFooterClear() throws {
    let small = CGRect(x: 0, y: 40, width: 1024, height: 700)
    let result = try #require(DragToSettings.placement(for: small, screens: [small]))
    let guide = CGRect(origin: result.origin, size: abs(result.angle) == 90 ? DragToSettings.sideSize : DragToSettings.size)
    #expect(small.contains(guide))
    #expect(guide.minY > small.minY + 80)
    #expect(guide.maxX <= small.minX + 200)
}

@Test func permissionGuideFollowsMajorityDisplay() throws {
    let right = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let left = CGRect(x: -1280, y: -60, width: 1280, height: 800)
    let window = CGRect(x: -440, y: 100, width: 760, height: 620)
    let result = try #require(DragToSettings.placement(for: window, screens: [right, left]))
    #expect(left.contains(CGRect(origin: result.origin, size: abs(result.angle) == 90 ? DragToSettings.sideSize : DragToSettings.size)))
    #expect(DragToSettings.placement(for: window, screens: []) == nil)
}

@Test func browserBridgeFreshChromeSetup() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: home) }
    let id = "com.google.Chrome"
    let host = BrowserBridge.chromeHost(home: home, bundleID: id)
    #expect(!fm.fileExists(atPath: host.deletingLastPathComponent().path))
    try BrowserBridge.prepareChrome(home: home, bundleID: id)
    #expect(fm.fileExists(atPath: host.deletingLastPathComponent().path))
    #expect(!BrowserBridge.installed(home: home))
    try Data("{}".utf8).write(to: host)
    try BrowserBridge.prepareChrome(home: home, bundleID: id)
    #expect(try Data(contentsOf: host) == Data("{}".utf8))
    #expect(!fm.fileExists(atPath: BrowserBridge.chromeHost(home: home, bundleID: "com.google.Chrome.beta").path))
}

@MainActor @Test func onboardingPublishesPermissionChanges() {
    let model = OnboardingModel()
    model.step = .permissions
    model.perms.screenRecording = true
    #expect(!model.satisfied)
    var updates = 0
    let observation = model.objectWillChange.sink { updates += 1 }
    defer { observation.cancel() }
    model.perms.accessibility = true
    #expect(model.satisfied)
    #expect(updates == 1)
    model.perms.screenRecording = false
    #expect(!model.satisfied)
    #expect(updates == 2)
}

@MainActor @Test func onboardingUnnamedChromeRequiresItsOwnLiveConnection() {
    let setup: Set<String> = ["new.sock"]
    #expect(OnboardingModel.fallbackProfile(setup: setup, live: ["new.sock", "old.sock"]).state == .on)
    #expect(OnboardingModel.fallbackProfile(setup: setup, live: ["old.sock"]).state == .missing)
    #expect(OnboardingModel.fallbackProfile(setup: setup, live: []).state == .missing)
}

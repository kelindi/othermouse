import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import TCUDesk
import TCUProtocol

// MARK: Slots

private func app(_ pid: Int32, _ name: String = "App") -> DeskBook.App { .init(pid: pid, bundleID: "com.example.\(name)", name: name) }

@Test func slotsAreClaimedPerConversationAndReused() {
    let t0 = Date(timeIntervalSinceReferenceDate: 1000)
    var book = DeskBook()
    #expect(book.claim("a", now: t0)! == (1, true))
    #expect(book.claim("a", now: t0)! == (1, false))  // its own desk again
    #expect(book.claim("b", now: t0)! == (2, true))
    book.add(app(10), slot: 1)
    book.add(app(20), slot: 2)
    #expect(book.slot(of: 10) == 1 && book.slot(of: 20) == 2)
    #expect(book.desks[1]?.emptySince == nil)
    // The last app quits: the desk is up for reuse, and the next conversation takes it instead of a new display.
    #expect(book.remove(10, now: t0) == 1)
    #expect(book.desks[1]?.conversation == nil)
    #expect(book.claim("c", now: t0)! == (1, false))
    #expect(book.desks[1]?.conversation == "c")
    // Full: nil (the launch then goes to the user's display as before desks).
    #expect(book.claim("d", now: t0)! == (3, true))
    #expect(book.claim("e", now: t0)! == (4, true))
    #expect(book.claim("f", now: t0) == nil)
    // A freed slot number comes back (its serial: macOS restores where that slot was parked).
    book.drop(3)
    #expect(book.claim("f", now: t0)! == (3, true))
}

@Test func emptyDesksExpireAfterTheGrace() {
    let t0 = Date(timeIntervalSinceReferenceDate: 1000)
    var book = DeskBook()
    _ = book.claim("a", now: t0)
    #expect(book.expired(now: t0 + 1).isEmpty)
    #expect(book.expired(now: t0 + DeskBook.idleGrace) == [1])  // a launch that never landed
    book.add(app(10), slot: 1)
    #expect(book.expired(now: t0 + 1000).isEmpty)  // never with an app inside
    book.add(app(11), slot: 1)
    #expect(book.remove(10, now: t0) == nil)  // not the last one
    #expect(book.remove(11, now: t0 + 50) == 1)
    #expect(book.expired(now: t0 + 60).isEmpty)
    #expect(book.expired(now: t0 + 50 + DeskBook.idleGrace) == [1])
    #expect(book.remove(99) == nil)
}

@Test func deskAppsHereAndFind() {
    var book = DeskBook()
    _ = book.claim("a")
    book.add(app(10, "Calculator"), slot: 1)
    book.add(app(11, "Chess"), slot: 1)
    #expect(book.deskPIDs == [10, 11])
    book.setHere(10, true)
    #expect(book.deskPIDs == [11])  // brought here: no longer kept out of the front
    #expect(book.slot(of: 10) == 1)  // still the desk's (Send Back)
    #expect(book.find("11")?.name == "Chess")
    #expect(book.find("com.example.Calculator")?.pid == 10)
    #expect(book.find("chess")?.pid == 11)
    #expect(book.find("Notes") == nil)
    // An app moving desks is only in one.
    _ = book.claim("b")
    book.add(app(11, "Chess"), slot: 2)
    #expect(book.desks[1]?.apps.map(\.pid) == [10])
}

// MARK: Geometry

@Test func parksAtTheMainDisplaysBottomRightCorner() {
    for main in [CGSize(width: 1728, height: 1117), CGSize(width: 1920, height: 1080), CGSize(width: 2560, height: 1440)] {
        let o = DeskGeometry.parkOrigins(physical: [CGRect(origin: .zero, size: main)], sizes: [DeskGeometry.size])
        #expect(o == [CGPoint(x: main.width, y: main.height)])
    }
    // Several desks chain diagonally, each touching the previous one's far corner.
    let s = DeskGeometry.size
    let o = DeskGeometry.parkOrigins(physical: [CGRect(x: 0, y: 0, width: 1728, height: 1117)], sizes: [s, s, s])
    #expect(o == [CGPoint(x: 1728, y: 1117), CGPoint(x: 1728 + s.width, y: 1117 + s.height),
                  CGPoint(x: 1728 + 2 * s.width, y: 1117 + 2 * s.height)])
    #expect(DeskGeometry.parkOrigins(physical: [], sizes: [s]).isEmpty)
}

@Test func parkingAvoidsTheUsersOtherDisplays() {
    let main = CGRect(x: 0, y: 0, width: 1728, height: 1117), s = DeskGeometry.size
    // A taller external display to the right reaches below main's bottom-right corner: that corner would overlap it.
    let right = CGRect(x: 1728, y: -200, width: 2560, height: 1440)
    let o = DeskGeometry.parkOrigins(physical: [main, right], sizes: [s])
    #expect(o == [CGPoint(x: -s.width, y: 1117)])  // main's bottom-left instead
    let r = CGRect(origin: o[0], size: s)
    #expect(!DeskGeometry.blocks(r, main) && !DeskGeometry.blocks(r, right))
    // An external display below main: bottom-right would share its top edge.
    let below = CGRect(x: 0, y: 1117, width: 3000, height: 1200)
    let o2 = DeskGeometry.parkOrigins(physical: [main, below], sizes: [s])
    #expect(o2.allSatisfy { p in [main, below].allSatisfy { !DeskGeometry.blocks(CGRect(origin: p, size: s), $0) } })
}

@Test func edgeContactVersusCornerContact() {
    let a = CGRect(x: 0, y: 0, width: 100, height: 100)
    #expect(!DeskGeometry.blocks(a, CGRect(x: 100, y: 100, width: 50, height: 50)))   // corner only
    #expect(DeskGeometry.blocks(a, CGRect(x: 100, y: 99, width: 50, height: 50)))     // 1 pt of shared edge
    #expect(DeskGeometry.blocks(a, CGRect(x: 50, y: 100, width: 50, height: 50)))     // shares the bottom edge
    #expect(DeskGeometry.blocks(a, CGRect(x: 50, y: 50, width: 100, height: 100)))    // overlaps
    #expect(!DeskGeometry.blocks(a, CGRect(x: 200, y: 0, width: 50, height: 50)))     // apart
}

@Test func pointerClampMaths() {
    let main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    let desk = CGRect(x: 1728, y: 1117, width: 1440, height: 900)
    // Across the corner: back to main's last pixel.
    #expect(DeskGeometry.clamp(CGPoint(x: 1730, y: 1120), desks: [desk], physical: [main]) == CGPoint(x: 1727, y: 1116))
    // Deep inside: nearest point of main.
    #expect(DeskGeometry.clamp(CGPoint(x: 2000, y: 1500), desks: [desk], physical: [main]) == CGPoint(x: 1727, y: 1116))
    // Outside any desk: left alone.
    #expect(DeskGeometry.clamp(CGPoint(x: 500, y: 500), desks: [desk], physical: [main]) == nil)
    #expect(DeskGeometry.clamp(CGPoint(x: 2000, y: 1500), desks: [], physical: [main]) == nil)
    // With a second user display nearer, it goes there.
    let side = CGRect(x: 3168, y: 1117, width: 1000, height: 900)
    #expect(DeskGeometry.clamp(CGPoint(x: 3100, y: 1500), desks: [desk], physical: [main, side]) == CGPoint(x: 3168, y: 1500))
}

@Test func windowsAreCascadedInsideTheArea() {
    let area = CGRect(x: 1728, y: 1117, width: 1440, height: 900)
    let p = DeskGeometry.cascade(CGSize(width: 400, height: 300), index: 0, in: area)
    #expect(p == CGPoint(x: area.midX - 200, y: area.midY - 150))
    #expect(DeskGeometry.cascade(CGSize(width: 400, height: 300), index: 1, in: area) == CGPoint(x: p.x + 30, y: p.y + 30))
    // Larger than the desk: the title bar stays inside, below the menu bar.
    #expect(DeskGeometry.cascade(CGSize(width: 2000, height: 1200), index: 0, in: area) == CGPoint(x: area.minX + 20, y: area.minY + 40))
}

// MARK: Policy

@Test func onlyAppsThisLaunchStartsGoToADesk() {
    #expect(DeskPolicy.shouldPlace(enabled: true, available: true, alreadyRunning: false))
    #expect(!DeskPolicy.shouldPlace(enabled: true, available: true, alreadyRunning: true))   // the user's own app
    #expect(!DeskPolicy.shouldPlace(enabled: false, available: true, alreadyRunning: false))  // off by default
    #expect(!DeskPolicy.shouldPlace(enabled: true, available: false, alreadyRunning: false))
    #expect(!DeskPolicy.enabled(config: false, environment: [:]))
    #expect(DeskPolicy.enabled(config: true, environment: [:]))
    #expect(DeskPolicy.enabled(config: false, environment: [DeskText.environmentKey: "1"]))
    #expect(!DeskPolicy.enabled(config: true, environment: [DeskText.environmentKey: "0"]))
}

// MARK: Manager (fake driver)

@MainActor private final class FakeDriver: DeskDriver {
    var log: [String] = []
    var available = true
    var main = CGRect(x: 0, y: 0, width: 1728, height: 1117)
    var online: [CGDirectDisplayID: CGRect] = [:]
    var windows: [Int32: CGRect] = [:]  // one window per pid
    var front: Int32? = 1
    var alive: Set<Int32> = []
    var nextID: CGDirectDisplayID = 100
    var failCreate = false
    var ignoredMoves = 0
    var revealedWindow: CGWindowID?

    func createDisplay(slot: Int, size: CGSize, onTerminate: @escaping @MainActor () -> Void) async -> DeskDisplayHandle? {
        guard !failCreate else { return nil }
        nextID += 1
        online[nextID] = CGRect(origin: CGPoint(x: -size.width, y: 0), size: size)  // where macOS first puts it
        log.append("create \(slot)")
        return DeskDisplayHandle(id: nextID, keepAlive: NSObject())
    }
    func release(_ handle: DeskDisplayHandle) { online[handle.id] = nil; log.append("release \(handle.id)") }
    func physicalDisplays() -> [CGRect] { [main] }
    func bounds(of id: CGDirectDisplayID) -> CGRect? { online[id] }
    func park(_ placements: [(id: CGDirectDisplayID, origin: CGPoint)]) async {
        for p in placements { online[p.id]?.origin = p.origin; log.append("park \(p.id) \(Int(p.origin.x)),\(Int(p.origin.y))") }
    }
    func currentSpace(of id: CGDirectDisplayID) -> UInt64? { online[id] != nil ? UInt64(id) * 10 : 1 }
    func assign(pid: Int32, space: UInt64) { log.append("assign \(pid) \(space)") }
    func moveWindows(of pid: Int32, into area: CGRect) -> Int {
        guard windows[pid] != nil else { return 0 }
        if ignoredMoves > 0 { ignoredMoves -= 1; return 1 } // AX accepted, window server hasn't moved it
        windows[pid]!.origin = DeskGeometry.cascade(windows[pid]!.size, index: 0, in: area)
        log.append("move \(pid) \(area == main ? "main" : "desk")")
        return 1
    }
    func waitForWindows(of pid: Int32) async {}
    func windowFrames(of pids: Set<Int32>) -> [Int32: [CGRect]] {
        windows.filter { pids.contains($0.key) }.mapValues { [$0] }
    }
    func windowOwners(in area: CGRect) -> Set<Int32> { Set(windows.filter { area.intersects($0.value) }.keys) }
    func setFence(desks: [CGRect], physical: [CGRect]) { log.append("fence \(desks.count)") }
    func frontmost() -> Int32? { front }
    func reveal(_ pid: Int32, windowID: CGWindowID?) { revealedWindow = windowID; front = pid; log.append("activate \(pid)") }
    func frontOther(than pid: Int32, excluding: Set<Int32>) { front = 1; log.append("front other") }
    func appInfo(_ pid: Int32) -> (bundleID: String, name: String)? { ("com.example.\(pid)", "App\(pid)") }
    func isAlive(_ pid: Int32) -> Bool { alive.contains(pid) }
}

@MainActor private func manager(_ driver: FakeDriver, enabled: Bool = true) -> DeskManager {
    let m = DeskManager(driver: driver)
    m.isEnabled = { enabled }
    return m
}

/// The launch path as PolicyEngine runs it: prepare → adopt → (window) → settle.
@MainActor private func launch(_ m: DeskManager, _ d: FakeDriver, pid: Int32, conversation: String = "a") async -> Int? {
    guard let slot = await m.prepare(conversation: conversation, alreadyRunning: false) else { return nil }
    d.alive.insert(pid)
    await m.adopt(pid: pid, slot: slot)
    d.windows[pid] = CGRect(x: 100, y: 100, width: 400, height: 300)  // opened on the main display before the assignment
    await m.settle(pid: pid)
    return slot
}

@Test @MainActor func launchCreatesParksAssignsThenMoves() async {
    let d = FakeDriver(), m = manager(d)
    #expect(await launch(m, d, pid: 50) == 1)
    #expect(d.log == ["create 1", "park 101 1728,1117", "fence 1", "assign 50 1010", "move 50 desk"])
    #expect(d.online[101]!.origin == CGPoint(x: 1728, y: 1117))
    #expect(d.online[101]!.contains(d.windows[50]!.origin))
    #expect(m.deskPIDs == [50])
    // Same conversation: same desk, no new display.
    d.log = []
    #expect(await launch(m, d, pid: 51) == 1)
    #expect(!d.log.contains { $0.hasPrefix("create") })
}

@Test @MainActor func noDeskWhenOffAlreadyRunningOrUnavailable() async {
    let d = FakeDriver()
    #expect(await manager(d, enabled: false).prepare(conversation: "a", alreadyRunning: false) == nil)
    #expect(await manager(d).prepare(conversation: "a", alreadyRunning: true) == nil)
    d.available = false
    #expect(await manager(d).prepare(conversation: "a", alreadyRunning: false) == nil)
    d.available = true
    d.failCreate = true
    let m = manager(d)
    #expect(await m.prepare(conversation: "a", alreadyRunning: false) == nil)
    #expect(m.isEmpty)  // the claim is given back
    #expect(d.log.isEmpty)
}

@Test @MainActor func teardownMovesWindowsOutBeforeReleasing() async {
    let d = FakeDriver(), m = manager(d)
    _ = await launch(m, d, pid: 50)
    _ = await launch(m, d, pid: 51)
    d.windows[77] = CGRect(x: 1900, y: 1300, width: 300, height: 200)  // some other app's window on the desk
    d.log = []
    m.releaseAll()
    let release = d.log.firstIndex(of: "release 101")!
    for pid in [50, 51, 77] {
        let move = d.log.firstIndex(of: "move \(pid) main")
        #expect(move != nil && move! < release, "\(pid) out before the release: \(d.log)")
        #expect(d.log.firstIndex(of: "assign \(pid) 1")! < release)  // new windows open on the main display's Space
    }
    #expect(d.log.last == "fence 0")
    #expect(d.online[101] == nil && m.isEmpty && m.deskPIDs.isEmpty)
    #expect(d.main.contains(d.windows[50]!.origin))
}

@Test @MainActor func deskIsReleasedAfterItsLastAppQuits() async {
    let d = FakeDriver(), m = manager(d)
    var clock = Date(timeIntervalSinceReferenceDate: 1000)
    m.now = { clock }
    _ = await launch(m, d, pid: 50)
    d.windows[50] = nil; d.alive = []
    m.appTerminated(pid: 50)
    m.releaseExpired()
    #expect(d.online[101] != nil)  // within the grace: kept for a relaunch
    #expect(m.status().desks.first?.conversation == nil)
    clock += DeskBook.idleGrace
    d.log = []
    m.releaseExpired()
    #expect(d.log.prefix(1) == ["release 101"])  // nothing left inside to move
    #expect(m.isEmpty)
    m.appTerminated(pid: 999)  // not a desk app: nothing happens
}

@Test @MainActor func bringingASharedWindowForwardPreservesItsPosition() async {
    let d = FakeDriver(), m = manager(d, enabled: false)
    d.alive.insert(42)
    let frame = CGRect(x: 120, y: 200, width: 600, height: 500)
    d.windows[42] = frame
    #expect(await m.bringHere(pid: 42, windowID: 7))
    #expect(d.log == ["activate 42"] && d.revealedWindow == 7)
    #expect(d.windows[42] == frame && m.isEmpty)
}

@Test @MainActor func bringHereVerifiesPlacementAndRetriesWithoutStealingFocus() async {
    let d = FakeDriver(), m = manager(d)
    _ = await launch(m, d, pid: 42)
    d.ignoredMoves = 1
    let move = Task { await m.bringHere(pid: 42) }
    for _ in 0..<100 where d.front != 42 { await Task.yield() }
    #expect(!m.deskPIDs.contains(42) && !m.status().desks[0].apps[0].here)
    d.front = 55
    #expect(await move.value)
    #expect(d.main.contains(d.windows[42]!) && m.status().desks[0].apps[0].here)
    #expect(d.front == 55)
}

@Test @MainActor func bringHereKeepsARetryAvailableWhenAXMovesFail() async {
    let d = FakeDriver(), m = manager(d)
    _ = await launch(m, d, pid: 42)
    d.ignoredMoves = 10
    #expect(await m.bringHere(pid: 42) == false)
    #expect(m.deskPIDs == [42] && !m.status().desks[0].apps[0].here && d.front != 42)
    d.ignoredMoves = 0
    #expect(await m.bringHere(pid: 42))
}

@Test @MainActor func bringHereAndSendBack() async throws {
    let d = FakeDriver(), m = manager(d)
    var changes = 0
    m.onChange = { changes += 1 }
    _ = await launch(m, d, pid: 50)
    d.log = []
    await m.bringHere(pid: 50)
    #expect(d.log == ["assign 50 1", "move 50 main", "activate 50"])
    #expect(m.deskPIDs.isEmpty && d.front == 50)
    #expect(m.status().desks[0].apps[0].here)
    d.log = []
    await m.sendBack(pid: 50)
    #expect(d.log == ["front other", "assign 50 1010", "move 50 desk"])  // the user's app in front before it goes
    #expect(m.deskPIDs == [50])
    #expect(changes >= 3)
    await m.bringHere(pid: 12345)  // not a desk app
    await #expect(throws: ServiceError.self) { try await m.move("Notes", to: .here) }
    #expect(try await m.move("50", to: .here).desks[0].apps[0].here)
}

@Test @MainActor func aLostDisplayIsRecreatedAndItsAppsPutBack() async {
    let d = FakeDriver(), m = manager(d)
    _ = await launch(m, d, pid: 50)
    d.online[101] = nil  // the window server ended it (or it did not survive sleep)
    d.windows[50]!.origin = CGPoint(x: 10, y: 10)  // its windows landed on the main display
    d.log = []
    await m.reconcile()
    #expect(d.log.starts(with: ["release 101", "create 1", "park 102 1728,1117", "fence 1", "assign 50 1020", "move 50 desk"]))
    #expect(d.online[102]!.contains(d.windows[50]!.origin))
    // Main display resolution changed: re-parked at the new corner; nothing to do when already there.
    d.main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    d.log = []
    await m.reconcile()
    #expect(d.log == ["park 102 1920,1080", "fence 1"])
    d.log = []
    await m.reconcile()
    #expect(d.log == ["fence 1"])
}

@Test @MainActor func turningDesksOffEmptiesThem() async {
    let d = FakeDriver()
    var on = true
    let m = DeskManager(driver: d)
    m.isEnabled = { on }
    _ = await launch(m, d, pid: 50)
    m.checkEnabled()
    #expect(!m.isEmpty)
    on = false
    m.checkEnabled()
    #expect(m.isEmpty && d.log.contains("move 50 main"))
}

// MARK: Live (opt-in): TCU_LIVE_DESKS=1 creates, parks and releases a real virtual display (no apps).

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TCU_LIVE_DESKS"] == "1"))
@MainActor struct LiveDeskDisplay {
    @Test func createParkRelease() async throws {
        _ = NSApplication.shared
        let driver = LiveDeskDriver()
        try #require(driver.available)
        let handle = try #require(await driver.createDisplay(slot: DeskBook.maxDesks, size: DeskGeometry.size) {})
        defer { driver.release(handle) }
        #expect(DeskDisplay.isDesk(handle.id))
        #expect(CGDisplaySerialNumber(handle.id) == UInt32(DeskBook.maxDesks))
        #expect(driver.currentSpace(of: handle.id) != nil)
        let origin = DeskGeometry.parkOrigins(physical: driver.physicalDisplays(), sizes: [DeskGeometry.size])[0]
        await driver.park([(handle.id, origin)])
        #expect(driver.bounds(of: handle.id)?.origin == origin)
        driver.release(handle)
        // This process only learns of the removal through a running AppKit event loop (the service has one): ask a
        // fresh process for the screen count instead.
        var gone = false
        for _ in 0..<30 where !gone {
            try await Task.sleep(for: .milliseconds(100))
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-l", "JavaScript", "-e", "ObjC.import('AppKit'); $.NSScreen.screens.count"]
            p.standardOutput = out
            try p.run(); p.waitUntilExit()
            let n = Int(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines))
            gone = n == driver.physicalDisplays().count
        }
        #expect(gone)
    }
}

// MARK: Keeping desk apps on their desks, Retina desks

@Test func straysAreWindowsOffTheirDeskOfAppsNotHere() {
    var book = DeskBook()
    _ = book.claim("a")
    book.add(.init(pid: 10, bundleID: "x", name: "X"), slot: 1)
    book.add(.init(pid: 11, bundleID: "y", name: "Y"), slot: 1)
    let desk = CGRect(x: 1728, y: 1117, width: 1440, height: 900)
    let onDesk = CGRect(x: 2000, y: 1300, width: 230, height: 400), onMain = CGRect(x: 700, y: 300, width: 230, height: 400)
    #expect(book.strays(windows: [10: [onDesk], 11: [onDesk]], areas: [1: desk]).isEmpty)
    #expect(book.strays(windows: [10: [onDesk, onMain], 11: [onDesk]], areas: [1: desk]) == [10])
    book.setHere(10, true)  // brought here by the user: its windows belong on the main display
    #expect(book.strays(windows: [10: [onMain]], areas: [1: desk]).isEmpty)
    #expect(book.strays(windows: [11: [onMain]], areas: [:]).isEmpty)  // the desk is gone (being recreated)
}

@Test func aNewProcessOfAnAppThatWasHereStartsOnItsDesk() {
    var book = DeskBook()
    _ = book.claim("a")
    var app = DeskBook.App(pid: 10, bundleID: "com.apple.calculator", name: "Calculator")
    app.here = true  // whatever a caller hands in, adding is never "here"
    book.add(app, slot: 1, now: Date(timeIntervalSince1970: 0))
    #expect(book.app(10)?.here == false && book.deskPIDs == [10])
    book.setHere(10, true)
    book.remove(10)
    book.add(.init(pid: 20, bundleID: "com.apple.calculator", name: "Calculator"), slot: 1)
    #expect(book.app(20)?.here == false && book.deskPIDs == [20])
    #expect(book.recentlyAdopted(now: Date()))
    #expect(!book.recentlyAdopted(now: Date() + DeskBook.launchWatch + 1))
}

@Test @MainActor func theKeeperPutsAWindowThatLandedOnTheMainDisplayBack() async {
    let d = FakeDriver(), m = manager(d)
    #expect(await launch(m, d, pid: 50) == 1)
    let desk = m.status().desks[0].bounds
    #expect(desk.contains(CGPoint(x: d.windows[50]!.midX, y: d.windows[50]!.midY)))
    // macOS restores the saved frame on the main display after our move, and the app fronts itself.
    d.windows[50] = CGRect(x: 700, y: 300, width: 230, height: 400)
    d.front = 50
    d.log = []
    m.keep()
    #expect(desk.contains(CGPoint(x: d.windows[50]!.midX, y: d.windows[50]!.midY)))
    #expect(d.log.contains("move 50 desk") && d.front != 50)
    // Brought here on purpose: left alone.
    await m.bringHere(pid: 50)
    d.log = []
    m.keep()
    #expect(!d.log.contains { $0.hasPrefix("move") } && d.front == 50)
    // Sent back: held on the desk again.
    await m.sendBack(pid: 50)
    d.windows[50] = CGRect(x: 10, y: 10, width: 230, height: 400)
    m.keep()
    #expect(desk.contains(CGPoint(x: d.windows[50]!.midX, y: d.windows[50]!.midY)))
}

@Test func desksPickThe2xModeThatLooksLikeTheirSize() {
    let modes = [DeskGeometry.Mode(width: 2880, height: 1800, pixelWidth: 2880, pixelHeight: 1800),
                 DeskGeometry.Mode(width: 1440, height: 900, pixelWidth: 1440, pixelHeight: 900),
                 DeskGeometry.Mode(width: 1440, height: 900, pixelWidth: 2880, pixelHeight: 1800)]
    #expect(DeskGeometry.pick(modes) == 2 && modes[2].scale == 2)
    #expect(DeskGeometry.pick(Array(modes.prefix(2))) == 1)            // no Retina mode: 1x at the same size
    #expect(DeskGeometry.pick(Array(modes.prefix(2)), scale: 1) == 1)
    #expect(DeskGeometry.pick([modes[0]]) == nil)                       // wrong size in points: recreate
    #expect(DeskGeometry.scale == 2 && DeskGeometry.size == CGSize(width: 1440, height: 900))
}

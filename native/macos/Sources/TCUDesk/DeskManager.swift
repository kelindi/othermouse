import CoreGraphics
import Foundation
import TCUProtocol

/// A live desk display: its id and the object that keeps it alive. A class, so `release` ends the display even while
/// copies of the handle are still around. Main actor only.
public final class DeskDisplayHandle: @unchecked Sendable {
    public let id: CGDirectDisplayID
    public var keepAlive: AnyObject?
    /// Backing pixels per point (2 for a Retina desk).
    public var scale: CGFloat = 1
    public init(id: CGDirectDisplayID, keepAlive: AnyObject?) { self.id = id; self.keepAlive = keepAlive }
}

/// The window-server side of desks (LiveDeskDriver: private CGVirtualDisplay, SkyLight spaces, AX moves, the pointer
/// fence); a fake in tests, so DeskManager's ordering is unit-tested.
@MainActor public protocol DeskDriver: AnyObject {
    var available: Bool { get }
    /// Creates the slot's display and returns once it is active and has a Space.
    func createDisplay(slot: Int, size: CGSize, onTerminate: @escaping @MainActor () -> Void) async -> DeskDisplayHandle?
    func release(_ handle: DeskDisplayHandle)
    /// Active user (non-desk) displays, global top-left, the main display first.
    func physicalDisplays() -> [CGRect]
    /// nil when the display is not online any more.
    func bounds(of id: CGDirectDisplayID) -> CGRect?
    /// Sets the origins for this session and waits (briefly) until they took.
    func park(_ placements: [(id: CGDirectDisplayID, origin: CGPoint)]) async
    /// The display's current Space (SkyLight managed spaces).
    func currentSpace(of id: CGDirectDisplayID) -> UInt64?
    func assign(pid: Int32, space: UInt64)
    /// Moves every window of `pid` into `area` (AX position: neither activates nor raises). Returns how many.
    @discardableResult func moveWindows(of pid: Int32, into area: CGRect) -> Int
    /// Waits (bounded) until AX lists a window of `pid`.
    func waitForWindows(of pid: Int32) async
    /// On-screen normal windows of `pids` (global top-left points), per pid.
    func windowFrames(of pids: Set<Int32>) -> [Int32: [CGRect]]
    /// Owners of the windows inside `area` (any app, not us).
    func windowOwners(in area: CGRect) -> Set<Int32>
    /// The pointer containment: on while `desks` is not empty.
    func setFence(desks: [CGRect], physical: [CGRect])
    func frontmost() -> Int32?
    func reveal(_ pid: Int32, windowID: CGWindowID?)
    /// Puts the app the user sees in front (the topmost window on a user display), not `pid` nor a desk app.
    func frontOther(than pid: Int32, excluding: Set<Int32>)
    func appInfo(_ pid: Int32) -> (bundleID: String, name: String)?
    func isAlive(_ pid: Int32) -> Bool
}

/// Desks keyed by conversation (thread id): created lazily for an agent's launch, parked off the user's displays,
/// released once empty. Lifetime rules: a desk is never released with windows in it (they would land on another Space
/// of the main display, out of AX's reach): every app's windows go to the main display first. Teardown on the last app
/// quitting (after `DeskBook.idleGrace`, so the conversation can reuse it), desks turned off, and service exit.
@MainActor public final class DeskManager {
    public static let shared = DeskManager(driver: LiveDeskDriver())

    /// Config + `TCU_DESKS` (TCUPolicy sets it). Off by default.
    public var isEnabled: @MainActor () -> Bool = { false }
    /// The desk apps changed (FocusGuard follows `deskPIDs`, the status menu reads `status`).
    public var onChange: (@MainActor () -> Void)?

    public static let placementChanged = Notification.Name("OtherMouseDeskPlacementChanged")
    public var onMoveFailed: (@MainActor (String) -> Void)?
    public func reportMoveFailure(pid: Int32) {
        onMoveFailed?(DeskText.moveFailed(driver.appInfo(pid)?.name ?? "app"))
    }

    let driver: DeskDriver
    private(set) var book = DeskBook()
    private var displays: [Int: DeskDisplayHandle] = [:]
    private var creating: [Int: Task<DeskDisplayHandle?, Never>] = [:]
    private var graceTimer: Timer?
    private var reconcileTask: Task<Void, Never>?
    /// Clock for the idle grace (tests, the live demo).
    public var now: () -> Date = { Date() }

    public init(driver: DeskDriver) { self.driver = driver }

    /// `TCU_DESK_TRACE=1`: what the manager does, on stderr (live debugging).
    nonisolated static let tracing = ProcessInfo.processInfo.environment["TCU_DESK_TRACE"] == "1"
    func trace(_ s: @autoclosure () -> String) {
        if Self.tracing { FileHandle.standardError.write(Data("desk: \(s())\n".utf8)) }
    }

    private var bringingHere: [Int32: UUID] = [:]
    public var deskPIDs: Set<Int32> { book.deskPIDs.subtracting(bringingHere.keys) }
    public var isEmpty: Bool { book.desks.isEmpty }
    public var available: Bool { driver.available }

    public func status() -> TCUDeskStatus {
        TCUDeskStatus(enabled: isEnabled(), desks: book.slots.compactMap { slot in
            guard let r = book.desks[slot] else { return nil }
            let id = displays[slot]?.id ?? 0
            return TCUDeskInfo(slot: slot, conversation: r.conversation, displayID: id, bounds: driver.bounds(of: id) ?? .zero,
                               apps: r.apps.map { TCUDeskApp(pid: $0.pid, bundleIdentifier: $0.bundleID, name: $0.name, here: $0.here) },
                                scale: displays[slot].map { Double($0.scale) })
        })
    }

    // MARK: Launch (PolicyEngine.launchHidden): prepare → open hidden → adopt → window → settle → unhide

    /// Before the app opens: the conversation's desk, created if needed. nil = launch normally (off, unavailable,
    /// all slots taken, or the display failed).
    public func prepare(conversation: String, alreadyRunning: Bool) async -> Int? {
        trace("prepare \(conversation) alreadyRunning=\(alreadyRunning) enabled=\(isEnabled()) available=\(driver.available) desks=\(book.slots)")
        guard DeskPolicy.shouldPlace(enabled: isEnabled(), available: driver.available, alreadyRunning: alreadyRunning),
              let (slot, _) = book.claim(conversation, now: now()) else { return nil }
        let d = await display(for: slot)
        trace("prepare slot \(slot) display \(d?.id ?? 0)")
        guard d != nil else {
            if book.desks[slot]?.apps.isEmpty == true { book.drop(slot) }
            return nil
        }
        armGraceTimer()
        return slot
    }

    /// The process exists (hidden): its space becomes the desk's, so every later window, panel and sheet opens there.
    @discardableResult
    public func adopt(pid: Int32, slot: Int) async -> Bool {
        trace("adopt \(pid) slot \(slot) alive=\(driver.isAlive(pid)) display=\(displays[slot]?.id ?? 0) space=\(displays[slot].flatMap { driver.currentSpace(of: $0.id) } ?? 0)")
        // A launch can hand back an instance that is quitting (relaunched right after a quit): never track a dead pid.
        guard driver.isAlive(pid), let handle = displays[slot] else { return false }
        // Its Space can be missing for a moment after the display was parked or switched to 2x: wait for it rather
        // than let the app open on the user's display.
        var space = driver.currentSpace(of: handle.id)
        for _ in 0..<40 where space == nil {
            try? await Task.sleep(for: .milliseconds(50))
            space = driver.currentSpace(of: handle.id)
        }
        // Tracked either way (here = false: only Bring Here sets it), so the keeper holds its windows on the desk.
        if let space { driver.assign(pid: pid, space: space) } else { trace("adopt \(pid): no Space yet; the keeper places it") }
        let info = driver.appInfo(pid)
        book.add(.init(pid: pid, bundleID: info?.bundleID ?? "", name: info?.name ?? "pid \(pid)"), slot: slot, now: now())
        onChange?()
        armKeeper()
        return true
    }

    /// It has a window (still hidden): move what opened before the space assignment took onto the desk.
    public func settle(pid: Int32) async {
        guard let area = area(of: pid) else { return }
        await driver.waitForWindows(of: pid)
        guard deskPIDs.contains(pid) else { return }  // the user switched during launch
        driver.moveWindows(of: pid, into: area)
    }

    // MARK: Keeping desk apps on their desks

    /// While any app is on a desk: a window of an app that is not "here" showing up on the user's display (macOS
    /// restoring a saved frame, the app moving itself, a window opened before its Space took) goes back to its desk, and
    /// the app leaves the front. Fast for `DeskBook.launchWatch` seconds after a launch, then a slower check.
    public func keep() {
        let pids = deskPIDs
        guard !pids.isEmpty else { return }
        let frames = driver.windowFrames(of: pids)
        var areas: [Int: CGRect] = [:]
        for slot in book.slots { if let id = displays[slot]?.id, let r = driver.bounds(of: id) { areas[slot] = r } }
        for pid in book.strays(windows: frames, areas: areas) {
            guard let slot = book.slot(of: pid), let id = displays[slot]?.id, let area = areas[slot] else { continue }
            trace("keep \(pid): window off its desk \(frames[pid] ?? []); back to desk \(slot)")
            if let space = driver.currentSpace(of: id) { driver.assign(pid: pid, space: space) }
            driver.moveWindows(of: pid, into: area)
            if driver.frontmost() == pid { driver.frontOther(than: pid, excluding: deskPIDs) }
        }
    }

    private var keepTimer: Timer?
    private var keepFast = false

    private func armKeeper() {
        let fast = book.recentlyAdopted(now: now())
        if keepTimer != nil, fast == keepFast { return }
        keepTimer?.invalidate()
        keepFast = fast
        // After the launch watch this is a safety net for a long-lived desk app: once a second is plenty.
        let timer = Timer.scheduledTimer(withTimeInterval: fast ? 0.1 : 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.book.deskPIDs.isEmpty { self.keepTimer?.invalidate(); self.keepTimer = nil; return }
                self.keep()
                if self.keepFast != self.book.recentlyAdopted(now: self.now()) { self.armKeeper() }
            }
        }
        timer.tolerance = fast ? 0.02 : 0.2
        keepTimer = timer
    }

    // MARK: The user's controls

    /// A shared app keeps its existing Space and window positions. For a desk app, suspend
    /// the keeper immediately but only offer Send Back once a real window reaches the screen.
    @discardableResult
    public func bringHere(pid: Int32, windowID: CGWindowID? = nil) async -> Bool {
        guard driver.isAlive(pid), let main = driver.physicalDisplays().first else { return false }
        let expected = ExpectedActivations.shared
        expected.userSelected(pid: pid)
        expected.expect(pid: pid, for: 2)
        guard let slot = book.slot(of: pid), book.app(pid)?.here == false else {
            driver.reveal(pid, windowID: windowID)
            return true
        }
        let request = UUID()
        bringingHere[pid] = request
        onChange?()
        defer {
            if bringingHere[pid] == request {
                bringingHere[pid] = nil
                onChange?()
                armKeeper()
                NotificationCenter.default.post(name: Self.placementChanged, object: self)
            }
        }
        // Space assignment and unminimizing can finish after AX reports success. Retry
        // placement without repeatedly activating the app over a later user switch.
        for delay in [0, 80, 160, 320, 500] {
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard bringingHere[pid] == request, book.slot(of: pid) == slot, driver.isAlive(pid) else { return false }
            if let space = mainSpace { driver.assign(pid: pid, space: space) }
            driver.moveWindows(of: pid, into: main)
            if delay == 0 { driver.reveal(pid, windowID: windowID) }
            let windows = driver.windowFrames(of: [pid])[pid] ?? []
            if !windows.isEmpty, windows.allSatisfy({ main.contains(CGPoint(x: $0.midX, y: $0.midY)) }) {
                book.setHere(pid, true)
                return true
            }
        }
        // Undo the failed assignment too. An invisible front app would otherwise
        // continue receiving the user's keystrokes after the failure message.
        await sendBack(pid: pid)
        trace("bringHere failed for \(pid)")
        return false
    }

    /// Back onto its desk; the user's previous app comes to the front if it was in front.
    public func sendBack(pid: Int32) async {
        guard let slot = book.slot(of: pid), let handle = displays[slot], let area = driver.bounds(of: handle.id) else { return }
        bringingHere[pid] = nil
        book.setHere(pid, false)
        onChange?()
        if driver.frontmost() == pid { driver.frontOther(than: pid, excluding: deskPIDs) }
        if let space = driver.currentSpace(of: handle.id) { driver.assign(pid: pid, space: space) }
        driver.moveWindows(of: pid, into: area)
        armKeeper()
        NotificationCenter.default.post(name: Self.placementChanged, object: self)
    }

    /// `TCUDeskMoveAppRequest`: `query` is a pid, bundle id or name among the desk apps.
    public func move(_ query: String, to destination: TCUDeskMoveAppRequest.Destination) async throws -> TCUDeskStatus {
        guard let app = book.find(query) else { throw ServiceError(.invalidApp, DeskText.notOnDesk(query)) }
        switch destination {
        case .here:
            guard await bringHere(pid: app.pid) else { throw ServiceError(.unknownError, DeskText.moveFailed(app.name)) }
        case .back: await sendBack(pid: app.pid)
        }
        return status()
    }

    // MARK: Teardown

    /// NSWorkspace: an app quit.
    public func appTerminated(pid: Int32) {
        guard book.slot(of: pid) != nil else { return }
        bringingHere[pid] = nil
        book.remove(pid, now: now())
        onChange?()
        armGraceTimer()
    }

    /// Releases the desks that stayed empty for `DeskBook.idleGrace`.
    public func releaseExpired() {
        let expired = book.expired(now: now())
        for slot in expired { teardown(slot) }
        if !expired.isEmpty { Task { await repark() } }
    }

    /// Desks turned off, or the service exits: every desk, windows out first. Synchronous (willTerminate, signals).
    public func releaseAll() {
        guard !book.desks.isEmpty || !displays.isEmpty else { return }
        for slot in Set(book.slots).union(displays.keys).sorted() { teardown(slot) }
        driver.setFence(desks: [], physical: [])
    }

    /// Config changed (or the periodic check): desks that were turned off go away now.
    public func checkEnabled() { if !isEnabled() { releaseAll() } }

    /// Windows to the main display (every desk app's, then any other window still inside), then the display goes.
    private func teardown(_ slot: Int) {
        if let handle = displays[slot] {
            let main = driver.physicalDisplays().first ?? CGRect(origin: .zero, size: DeskGeometry.size)
            let space = mainSpace
            let tracked = (book.desks[slot]?.apps ?? []).filter { !$0.here }.map(\.pid)
            let area = driver.bounds(of: handle.id)
            let strays = area.map { driver.windowOwners(in: $0) } ?? []
            for pid in tracked + strays.subtracting(tracked).sorted() {
                if let space { driver.assign(pid: pid, space: space) }
                driver.moveWindows(of: pid, into: main)
            }
            displays[slot] = nil
            driver.release(handle)
        }
        creating[slot]?.cancel()
        creating[slot] = nil
        for app in book.desks[slot]?.apps ?? [] { bringingHere[app.pid] = nil }
        book.drop(slot)
        onChange?()
        updateFence()
    }

    // MARK: Displays

    private var mainSpace: UInt64? { driver.currentSpace(of: CGMainDisplayID()) }

    private func area(of pid: Int32) -> CGRect? {
        guard let slot = book.slot(of: pid), let id = displays[slot]?.id else { return nil }
        return driver.bounds(of: id)
    }

    private func display(for slot: Int) async -> DeskDisplayHandle? {
        if let d = displays[slot] { return d }
        if let pending = creating[slot] { return await pending.value }
        let task = Task { @MainActor [weak self] () -> DeskDisplayHandle? in
            guard let self else { return nil }
            let handle = await driver.createDisplay(slot: slot, size: DeskGeometry.size) { [weak self] in
                self?.displaysChanged()  // the window server ended it
            }
            guard let handle, !Task.isCancelled else { return nil }
            displays[slot] = handle
            DeskSignals.install { [weak self] in self?.releaseAll() }
            await repark()
            return handle
        }
        creating[slot] = task
        let handle = await task.value
        creating[slot] = nil
        return handle
    }

    /// Puts every desk at its corner of the current arrangement (only those not already there).
    func repark() async {
        let physical = driver.physicalDisplays()
        let slots = displays.keys.sorted()
        let origins = DeskGeometry.parkOrigins(physical: physical, sizes: slots.map { _ in DeskGeometry.size })
        let moves = zip(slots, origins).compactMap { slot, origin -> (id: CGDirectDisplayID, origin: CGPoint)? in
            guard let id = displays[slot]?.id, driver.bounds(of: id)?.origin != origin else { return nil }
            return (id, origin)
        }
        if !moves.isEmpty { await driver.park(moves) }
        updateFence()
    }

    private func updateFence() {
        let rects = displays.values.compactMap { driver.bounds(of: $0.id) }
        driver.setFence(desks: rects, physical: rects.isEmpty ? [] : driver.physicalDisplays())
    }

    /// Display reconfiguration (main resolution or arrangement), wake, or a desk display ended: debounced re-check.
    public func displaysChanged() {
        guard !isEmpty else { return }
        reconcileTask?.cancel()
        reconcileTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            await self.reconcile()
        }
    }

    /// A desk display that went away (window server, sleep) is created again with its slot's serial and its apps are
    /// put back (their windows landed on the main display); the rest are re-parked.
    func reconcile() async {
        for (slot, handle) in displays where driver.bounds(of: handle.id) == nil {
            displays[slot] = nil
            driver.release(handle)
            guard await display(for: slot) != nil else { teardown(slot); continue }
            for app in book.desks[slot]?.apps ?? [] where deskPIDs.contains(app.pid) {
                guard let area = area(of: app.pid), let id = displays[slot]?.id else { continue }
                if let space = driver.currentSpace(of: id) { driver.assign(pid: app.pid, space: space) }
                driver.moveWindows(of: app.pid, into: area)
            }
        }
        await repark()
    }

    private func armGraceTimer() {
        guard graceTimer == nil else { return }
        // Also how a hand-edited config that turns desks off is noticed (in-process writes call checkEnabled at once).
        graceTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for pid in self.book.desks.values.flatMap(\.apps).map(\.pid) where !self.driver.isAlive(pid) {
                    self.appTerminated(pid: pid)  // a quit notification that came before the app was tracked
                }
                self.checkEnabled()
                self.releaseExpired()
                if self.book.desks.isEmpty { self.graceTimer?.invalidate(); self.graceTimer = nil }
            }
        }
    }
}

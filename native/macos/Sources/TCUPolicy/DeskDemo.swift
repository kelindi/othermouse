import AppKit
import TCUProtocol
import TCUDesk

// MARK: Live desk check (`TCUService --desk-demo [app path]`)

extension TCUPolicyModule {
    /// Runs the agent launch path with desks on against one stock app that is not running, from a terminal that has
    /// Accessibility: launch onto a desk (watching for any frame of it on a user display), the focus guard, the
    /// pointer fence, Bring Here / Send Back, teardown with the app running (windows out first), and release after the
    /// last app quits. Prints PASS/FAIL lines, quits the app and leaves no display behind. Never starts IPC.
    @MainActor
    public static func runDeskDemo(appPath: String, setFront: (@Sendable (Int32) -> Bool)?,
                                   viewerCheck: (@MainActor (Int32, (@MainActor () async -> Void)?) async -> [(Bool, String)])? = nil) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        setvbuf(stdout, nil, _IONBF, 0)
        Task { @MainActor in
            var demo = DeskDemo(appPath: appPath, setFront: setFront, viewerCheck: viewerCheck)
            let ok = await demo.run()
            DeskManager.shared.releaseAll()
            exit(ok ? 0 : 1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { print("FAIL timeout"); DeskManager.shared.releaseAll(); exit(2) }
        app.run()
        exit(0)
    }
}

@MainActor private struct DeskDemo {
    let appPath: String
    let setFront: (@Sendable (Int32) -> Bool)?
    /// The desk viewer's own live check (TCUViewer), run while the agent's session is open.
    let viewerCheck: (@MainActor (Int32, (@MainActor () async -> Void)?) async -> [(Bool, String)])?
    private var failures = 0

    init(appPath: String, setFront: (@Sendable (Int32) -> Bool)?, viewerCheck: (@MainActor (Int32, (@MainActor () async -> Void)?) async -> [(Bool, String)])?) {
        self.appPath = appPath; self.setFront = setFront; self.viewerCheck = viewerCheck
    }

    mutating func check(_ ok: Bool, _ what: String) {
        print("\(ok ? "PASS" : "FAIL") \(what)")
        if !ok { failures += 1 }
    }

    func sleep(_ s: Double) async { try? await Task.sleep(for: .milliseconds(Int(s * 1000))) }

    static func frames(_ pid: Int32) -> [(CGRect, Bool)] {
        (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []).compactMap { w in
            guard (w[kCGWindowOwnerPID as String] as? Int32) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
                  r.width > 40, r.height > 40 else { return nil }
            return (r, w[kCGWindowIsOnscreen as String] as? Bool ?? false)
        }
    }

    static func onUserDisplay(_ r: CGRect) -> Bool { !DeskDisplay.contains(CGPoint(x: r.midX, y: r.midY)) }

    mutating func run() async -> Bool {
        guard let bundle = Bundle(path: appPath), let bundleID = bundle.bundleIdentifier else {
            print("FAIL no app at \(appPath)"); return false
        }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else {
            print("SKIP \(bundleID) is already running (the demo never touches the user's apps)"); return true
        }
        let desks = DeskManager.shared
        guard desks.available else { print("FAIL virtual displays or SkyLight spaces unavailable"); return false }
        print("accessibility trusted: \(AXIsProcessTrusted())")
        FocusGuard.shared.setFront = setFront
        TCUDeskModule.start(isEnabled: { true }, setFront: setFront) { FocusGuard.shared.setDeskApps(DeskManager.shared.deskPIDs) }
        let target = AppTarget(bundleIdentifier: bundleID, appPath: appPath,
                               displayName: FileManager.default.displayName(atPath: appPath))

        // 1. Launch onto a desk, sampling the app's windows every 2 ms for any visible frame on a user display.
        let flashes = FlashWatch(bundleID: bundleID)
        flashes.start()
        let t0 = Date()
        var pid: Int32 = 0
        var viaRouter: (String, String?)?  // tree, screenshot path
        var routerCtx: RequestContext?  // its turn ends after the launch checks (the viewer shows only during the session)
        // Calculator with both permissions: the agent's real path through the service router (gate → launch →
        // snapshot), so AX, screenshots and input are checked on the desk too.
        let permissions = PermissionsWindowController.status()
        print("screen recording: \(permissions.screenRecording)")
        if bundleID == TestDrive.app, permissions.accessibility, permissions.screenRecording, let router = TestDrive.router {
            let ctx = RequestContext(senderPID: getpid(), turn: TurnMetadata(threadID: "desk-demo", turnID: UUID().uuidString))
            do {
                let data = try await router.handle(typeName: ComputerUseIPCAppStartRequest.typeName,
                                                   request: JSONEncoder().encode(ComputerUseIPCAppStartRequest(app: bundleID)), context: ctx)
                let r = try JSONDecoder().decode(ComputerUseIPCSnapshotResult.self, from: data)
                pid = r.app.pid
                viaRouter = (r.snapshot.text, r.snapshot.screenshot?.url.path)
                func act(_ a: ComputerUseIPCAction) async throws {
                    _ = try await router.handle(typeName: ComputerUseIPCAppPerformActionRequest.typeName,
                                                request: JSONEncoder().encode(ComputerUseIPCAppPerformActionRequest(app: bundleID, action: a)),
                                                context: ctx)
                    await sleep(0.4)
                }
                if let clear = TestDrive.button(in: r.snapshot.text, named: TestDrive.keys[0]) {
                    try await act(.click(at: .elementID(clear), mouseButton: 0, clickCount: 1, duration: nil, key: nil))
                }
                try await act(.type("789"))  // key events to the pid
                let after = try await router.handle(typeName: ComputerUseIPCAppGetSnapshotRequest.typeName,
                                                    request: JSONEncoder().encode(ComputerUseIPCAppGetSnapshotRequest(app: bundleID, disableDiff: true)),
                                                    context: ctx)
                let tree = try JSONDecoder().decode(ComputerUseIPCSnapshotResult.self, from: after).snapshot.text
                check(tree.contains("789"), "typing reached the desk app (tree shows 789: \(tree.split(separator: "\n").filter { $0.contains("789") }.prefix(1)))")
                routerCtx = ctx
            } catch { print("FAIL router path: \(error)"); return false }
        } else {
            do { pid = try await PolicyEngine.Environment.launchHidden(target, conversation: "desk-demo") } catch {
                print("FAIL launch: \(error)"); return false
            }
        }
        if let (tree, shot) = viaRouter {
            check(!tree.isEmpty, "AX tree of the desk app (\(tree.split(separator: "\n").count) lines)")
            let pixels = shot.flatMap { NSImageRep(contentsOfFile: $0) }.map { CGSize(width: $0.pixelsWide, height: $0.pixelsHigh) }
            let window = Self.frames(pid).first(where: \.1)?.0
            let scale = desks.status().desks.first?.scale ?? 1
            print("desk scale \(scale); agent screenshot \(pixels ?? .zero) px for a \(window?.size ?? .zero) pt window")
            check(pixels != nil && window.map { abs((pixels?.width ?? 0) - $0.width * scale) < 2 } == true,
                  "screenshot of the desk window at the desk's scale \(scale) (\(pixels ?? .zero) px for \(window ?? .zero))")
            check(scale == Double(DeskGeometry.scale), "the desk is a Retina desk (scale \(scale))")
        }
        print(String(format: "launched pid %d in %.2f s; desks: %@", pid, Date().timeIntervalSince(t0), "\(desks.status().desks.map { "\($0.slot)@\($0.bounds)" })"))
        await sleep(2.5)  // apps front themselves ~1.5 s after a background launch
        let hits = flashes.stop()
        check(hits.isEmpty, "no frame on a user display during launch \(hits.prefix(3))")
        if let ctx = routerCtx, let router = TestDrive.router {
            // The agent keeps working while the user steps in: a click on Calculator's display area (changes nothing).
            let agentClick: @MainActor () async -> Void = {
                let req = ComputerUseIPCAppPerformActionRequest(app: bundleID, action: .click(at: .coordinate(CGPoint(x: 40, y: 90)),
                                                                                              mouseButton: 0, clickCount: 1, duration: nil, key: nil))
                _ = try? await router.handle(typeName: ComputerUseIPCAppPerformActionRequest.typeName,
                                             request: JSONEncoder().encode(req), context: ctx)
            }
            if let viewerCheck { for (ok, what) in await viewerCheck(pid, agentClick) { check(ok, what) } }
            checkMenu(session: true)
            await PolicyEngine.shared.turnEnded(threadID: "desk-demo", turnID: ctx.turn?.turnID)
            await sleep(0.5)
            checkMenu(session: false)
        }
        let onDesk = Self.frames(pid).filter(\.1)
        check(!onDesk.isEmpty && onDesk.allSatisfy { !Self.onUserDisplay($0.0) }, "on-screen windows are on the desk: \(onDesk.map(\.0))")
        check(desks.deskPIDs.contains(pid), "counted as a desk app")
        check(NSWorkspace.shared.frontmostApplication?.processIdentifier != pid,
              "never frontmost (front: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"))")
        let display = desks.status().desks.first?.displayID ?? 0
        check(CGDisplayVendorNumber(display) == DeskDisplay.vendorID && CGDisplaySerialNumber(display) == 1,
              "display \(display) has the desk vendor and slot serial")
        if let main = NSScreen.screens.first?.frame, let desk = desks.status().desks.first?.bounds {
            check(desk.origin == CGPoint(x: main.maxX, y: main.maxY), "parked at main's bottom-right corner: \(desk)")
        }

        // 1b. A window the app opens later (File > New…, pressed through AX) opens on the desk too.
        let before = Self.frames(pid).filter(\.1).count
        if Self.pressNew(pid) {
            await sleep(1.2)
            let all = Self.frames(pid).filter(\.1)
            check(all.count > before && all.allSatisfy { !Self.onUserDisplay($0.0) }, "a later window opens on the desk: \(all.map(\.0))")
        }

        // 2. Focus guard: the desk app is fronted (as an app that activates itself would be) and sent back.
        if setFront != nil {
            _ = setFront?(pid)  // as the app's own front call would
            var seen: [String] = []
            for _ in 0..<6 { await sleep(0.1); seen.append(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?") }
            check(NSWorkspace.shared.frontmostApplication?.processIdentifier != pid, "a self-activated desk app is sent back \(seen)")
        }

        // 3. Pointer fence: a HID move onto the desk ends on a user display.
        let p0 = CGEvent(source: nil)?.location ?? .zero
        if let desk = desks.status().desks.first?.bounds,
           let e = CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved,
                           mouseCursorPosition: CGPoint(x: desk.midX, y: desk.midY), mouseButton: .left) {
            e.post(tap: .cghidEventTap)
            await sleep(0.1)
            let p = CGEvent(source: nil)?.location ?? .zero
            check(!desk.contains(p), "pointer kept off the desk (at \(p))")
            CGWarpMouseCursorPosition(p0)
            CGAssociateMouseAndMouseCursorPosition(1)
        }

        // 4. Bring Here / Send Back.
        desks.bringHere(pid: pid)
        await sleep(0.8)
        check(Self.frames(pid).filter(\.1).allSatisfy { Self.onUserDisplay($0.0) }, "Bring Here: windows on the user's display")
        check(!desks.deskPIDs.contains(pid), "Bring Here: no longer bounced")
        await desks.sendBack(pid: pid)
        await sleep(0.8)
        check(Self.frames(pid).filter(\.1).allSatisfy { !Self.onUserDisplay($0.0) }, "Send Back: windows on the desk")
        do {
            check(NSWorkspace.shared.frontmostApplication?.processIdentifier != pid, "Send Back: no longer in front")
        }

        // 4b. The relaunch sequence: brought here and sent back (above), quit, the desk released, then the agent opens it
        // again through the router. For 10 s every window stays on the desk, it is never frontmost, and it is not "here".
        if let router = TestDrive.router, bundleID == TestDrive.app {
            await quit(pid)
            await sleep(0.5)
            let realNow = desks.now
            desks.now = { realNow().addingTimeInterval(DeskBook.idleGrace + 1) }
            desks.releaseExpired()
            desks.now = realNow
            await sleep(1)
            check(desks.isEmpty && !Self.deskDisplaysOnline(), "relaunch: the old desk was released")
            let ctx = RequestContext(senderPID: getpid(), turn: TurnMetadata(threadID: "desk-demo", turnID: UUID().uuidString))
            let started = Date()
            var trace: [String] = []
            let watch = Task { @MainActor in
                var last = ""
                while !Task.isCancelled {
                    let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))
                    let frames = pids.flatMap { Self.frames($0) }.filter(\.1)
                    let onUser = frames.filter { Self.onUserDisplay($0.0) }.map(\.0)
                    let front = pids.contains(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)
                    let here = desks.status().desks.flatMap(\.apps).filter(\.here).map(\.pid)
                    let line = "user=\(onUser) front=\(front) here=\(here)"
                    if line != last { trace.append(String(format: "%.2f ", Date().timeIntervalSince(started)) + line); last = line }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            do {
                let data = try await router.handle(typeName: ComputerUseIPCAppGetSnapshotRequest.typeName,
                                                   request: JSONEncoder().encode(ComputerUseIPCAppGetSnapshotRequest(app: bundleID, disableDiff: true)),
                                                   context: ctx)
                pid = try JSONDecoder().decode(ComputerUseIPCSnapshotResult.self, from: data).app.pid
            } catch { print("FAIL relaunch through the router: \(error)"); watch.cancel(); return false }
            await sleep(10)
            watch.cancel()
            print("relaunch trace:\n  " + trace.joined(separator: "\n  "))
            let bad = trace.dropFirst().filter { !$0.contains("user=[]") || $0.contains("front=true") || !$0.hasSuffix("here=[]") }
            check(bad.isEmpty, "relaunch: on the desk, never in front, never here for 10 s \(bad.prefix(3))")
            check(desks.deskPIDs.contains(pid), "relaunch: counted as a desk app")
            await PolicyEngine.shared.turnEnded(threadID: "desk-demo", turnID: ctx.turn?.turnID)
        }

        // 5. Desks off with the app running: windows to the main display first, then the display goes.
        desks.releaseAll()
        await sleep(1)
        let after = Self.frames(pid).filter(\.1)
        check(!after.isEmpty && after.allSatisfy { Self.onUserDisplay($0.0) }, "teardown: windows on the user's display, still on screen")
        check(!Self.deskDisplaysOnline(), "teardown: no desk display left")

        // 6. Last app quitting: a new launch into a fresh desk, quit, release after the grace.
        await quit(pid)
        guard let pid2 = try? await PolicyEngine.Environment.launchHidden(target, conversation: "desk-demo") else {
            print("FAIL relaunch"); return false
        }
        await sleep(1.5)
        check(desks.deskPIDs.contains(pid2), "relaunch went onto a desk")
        await quit(pid2)
        await sleep(0.5)
        check(desks.status().desks.first?.apps.isEmpty == true, "the desk is empty after its last app quit")
        let realNow = desks.now
        desks.now = { realNow().addingTimeInterval(DeskBook.idleGrace + 1) }
        desks.releaseExpired()
        desks.now = realNow
        await sleep(1)
        check(desks.isEmpty && !Self.deskDisplaysOnline(), "released after the grace")
        return failures == 0
    }

    /// The status menu: the desk item sits indented under its app ("Stop Using <App>" during the session, the app's
    /// name after it); with desks off there is none.
    mutating func checkMenu(session: Bool) {
        func titles() -> [(String, Int, Bool)] {
            let menu = NSMenu()
            StatusItemController.populate(menu, target: nil, extra: [])
            return menu.items.map { ($0.title, $0.indentationLevel, $0.isEnabled) }
        }
        let items = titles()
        let name = DeskManager.shared.status().desks.first?.apps.first?.name ?? "?"
        let i = items.firstIndex { $0.0 == DeskText.bringHere(name) }
        let parent = i.flatMap { $0 > 0 ? items[$0 - 1].0 : nil }
        check(i.map { items[$0].1 == 1 } == true && parent == (session ? "Stop Using \(name)" : name),
              "status menu: \"\(DeskText.bringHere(name))\" indented under \"\(parent ?? "-")\"")
        let enabled = DeskManager.shared.isEnabled
        DeskManager.shared.isEnabled = { false }
        check(!titles().contains { $0.0.contains(DeskText.noun) || $0.0.hasPrefix("Bring ") }, "status menu: nothing desk-related with desks off")
        DeskManager.shared.isEnabled = enabled
    }

    /// Presses the first File menu item whose title starts with "New" (no activation). False when there is none.
    static func pressNew(_ pid: Int32) -> Bool {
        func attr<T>(_ e: AXUIElement, _ name: String) -> T? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v as? T : nil
        }
        func children(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute) ?? [] }
        guard let bar: AXUIElement = attr(AXUIElementCreateApplication(pid), kAXMenuBarAttribute),
              let file = children(bar).first(where: { (attr($0, kAXTitleAttribute) as String?) == "File" }),
              let menu = children(file).first,
              let item = children(menu).first(where: { ((attr($0, kAXTitleAttribute) as String?) ?? "").hasPrefix("New") })
        else { return false }
        print("pressing File > \((attr(item, kAXTitleAttribute) as String?) ?? "?")")
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    static func deskDisplaysOnline() -> Bool {
        var n: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &n)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
        CGGetOnlineDisplayList(n, &ids, &n)
        return ids.prefix(Int(n)).contains(where: DeskDisplay.isDesk)
    }

    /// Quits the demo's app.
    func quit(_ pid: Int32) async {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        app.terminate()
        for _ in 0..<50 where !app.isTerminated { await sleep(0.1) }
        if !app.isTerminated { app.forceTerminate() }
        await sleep(0.3)
        print("quit pid \(pid): terminated=\(app.isTerminated)")
    }
}

/// Samples the app's windows on a background thread; a hit is an on-screen, visible frame on a user display.
private final class FlashWatch: @unchecked Sendable {
    let bundleID: String
    private let lock = NSLock()
    private var running = true
    private var hits: [String] = []
    init(bundleID: String) { self.bundleID = bundleID }

    func start() {
        Thread { [self] in
            let t0 = Date()
            while lock.withLock({ running }) {
                let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier))
                if !pids.isEmpty {
                    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
                    for w in list {
                        guard let pid = w[kCGWindowOwnerPID as String] as? Int32, pids.contains(pid),
                              (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                              let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b),
                              r.width > 2, r.height > 2, !DeskDisplay.contains(CGPoint(x: r.midX, y: r.midY)) else { continue }
                        lock.withLock { hits.append(String(format: "%.3f %@", Date().timeIntervalSince(t0), "\(r)")) }
                    }
                }
                usleep(2000)
            }
        }.start()
    }

    func stop() -> [String] { lock.withLock { running = false; return hits } }
}

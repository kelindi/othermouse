import AppKit
import IOKit.pwr_mgt
import TCUPolicy
import TCUProtocol

/// Lock-screen auto-unlock, driver side. Opt-in: nothing here can open the screen unless an
/// admin ran `tcu-lockscreen.sh install` (plug-in + rule + driver.plist), and then only for a conversation that
/// has a session, during an attempt this driver started, with the guardian armed and no physical input seen.
enum ExtrasLockScreen {
    static func register(into router: RequestRouter) {
        guard Bundle.main.bundleIdentifier == "com.othermouse.app" else { return }   // the service process only
        MainActor.assumeIsolated { LockScreenService.shared.start() }
    }
}

let pressAnyKeyMessage = "Press any key or click to unlock"
let pausedMessage = "Automatic unlock is paused because physical input was detected."

/// What `tcu-lockscreen.sh install` left behind. Missing anything → not installed.
struct LockScreenInstall: Equatable, Sendable {
    static let configPath = "/Library/Application Support/TCU/driver.plist"
    static let pluginPath = "/Library/Security/SecurityAgentPlugins/TCULockScreen.bundle"
    var socketPath: String

    static func load(config: String = configPath, plugin: String = pluginPath) -> LockScreenInstall? {
        guard FileManager.default.fileExists(atPath: plugin), let d = NSDictionary(contentsOfFile: config),
              let socketPath = d["socketPath"] as? String, socketPath.hasPrefix("/") else { return nil }
        return LockScreenInstall(socketPath: socketPath)
    }
}

/// The unlock sequence with every side effect injected, so tests run it without a lock screen.
final class LockScreenUnlocker: @unchecked Sendable {
    struct Environment: Sendable {
        var install: @Sendable () -> LockScreenInstall?
        var hasSession: @Sendable (String) -> Bool
        var isLocked: @Sendable () -> Bool
        var startBroker: @Sendable (LockScreenInstall) -> Bool
        /// `IOPMAssertionDeclareUserActivity`: wake the display so loginwindow's field exists.
        var wake: @Sendable () -> Void
        /// Find loginwindow's empty password field and confirm it.
        var submit: @Sendable () async -> Bool
        var notify: @Sendable (String) -> Void
        var submitDelay: TimeInterval = 0.3
        var pollInterval: TimeInterval = 0.1
        var verificationDelay: TimeInterval = 2
    }

    let coordinator: LockScreenCoordinator
    let env: Environment
    private let lock = NSLock()
    private var opened: String?

    init(coordinator: LockScreenCoordinator, env: Environment) { self.coordinator = coordinator; self.env = env }

    /// The conversation the screen is currently open for because we opened it.
    var openedFor: String? { lock.withLock { opened } }
    func clearOpened() -> String? { lock.withLock { defer { opened = nil }; return opened } }

    /// `PolicyEngine.screenUnlocker`: true when the screen is now unlocked.
    func unlock(conversation: String) async -> Bool {
        guard let install = env.install() else { return false }
        let id: UUID
        switch coordinator.begin(conversation: conversation, hasSession: env.hasSession(conversation)) {
        case .success(let started): id = started
        case .failure(.paused): env.notify(pausedMessage); return false
        case .failure: return false
        }
        guard env.startBroker(install) else { coordinator.finish(id, unlocked: false); return false }
        env.wake()
        try? await Task.sleep(nanoseconds: UInt64(env.submitDelay * 1e9))
        var unlocked = false
        if await env.submit() {
            let deadline = Date().addingTimeInterval(env.verificationDelay)
            repeat {
                if !env.isLocked() { unlocked = true; break }
                try? await Task.sleep(nanoseconds: UInt64(env.pollInterval * 1e9))
            } while Date() < deadline
        }
        coordinator.finish(id, unlocked: unlocked)
        if unlocked { lock.withLock { opened = conversation } }
        return unlocked
    }
}

/// Live wiring: lock monitor, guardian tap, broker, the cover shown over an auto-unlocked screen, relock.
final class LockScreenService: AgentActivityObserver, @unchecked Sendable {
    static let shared = LockScreenService()

    let coordinator = LockScreenCoordinator()
    private(set) lazy var unlocker = LockScreenUnlocker(coordinator: coordinator, env: .live(service: self))
    private let lock = NSLock()
    private var broker: LockScreenBroker?

    @MainActor func start() {
        PolicyEngine.shared.screenUnlocker = { [unlocker] in await unlocker.unlock(conversation: $0) }
        AgentActivityHub.shared.add(self)
        let center = DistributedNotificationCenter.default()
        center.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LockScreenService.shared.screenLocked() }
        }
        center.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LockScreenService.shared.screenUnlocked() }
        }
    }

    @MainActor func screenLocked() {
        coordinator.screenLocked()
        LockScreenOverlay.hideCover()
        _ = unlocker.clearOpened()
        guard LockScreenInstall.load() != nil else { return }
        if Guardian.setActive(true) { coordinator.guardianArmed() }
    }

    @MainActor func screenUnlocked() {
        coordinator.screenUnlocked()
        if unlocker.openedFor == nil {
            Guardian.setActive(false)
            return
        }
        // We opened it: hide the desktop from passers-by; any physical input locks it again.
        LockScreenOverlay.showCover(pressAnyKeyMessage)
    }

    /// Called by the guardian tap for every physical event.
    @MainActor func physicalInput() {
        if unlocker.openedFor != nil {
            relock()
        } else if coordinator.physicalInput() {
            LockScreenOverlay.notify(pausedMessage)
        }
    }

    /// Turn end, Esc, or the last session of the conversation we unlocked for ended: lock again.
    func handle(_ event: AgentActivityEvent) async {
        switch event {
        case .turnEnded, .stoppedByUser, .sessionEnded:
            guard let conversation = unlocker.openedFor,
                  !PolicyEngine.shared.activeSessions.contains(where: { $0.conversation == conversation }) else { return }
            await MainActor.run { relock() }
        default: break
        }
    }

    @MainActor func relock() {
        _ = unlocker.clearOpened()
        LockScreenOverlay.hideCover()
        Relock.now()
    }

    func startBroker(_ install: LockScreenInstall) -> Bool {
        lock.withLock {
            if let broker, broker.isRunning, broker.path == install.socketPath { return true }
            broker?.stop()
            let b = LockScreenBroker(path: install.socketPath) { [coordinator] in coordinator.authorize() }
            do { try b.start() } catch {
                FileHandle.standardError.write(Data("TCUService: lock-screen broker: \(error)\n".utf8))
                return false
            }
            broker = b
            return true
        }
    }
}

extension LockScreenUnlocker.Environment {
    static func live(service: LockScreenService) -> Self {
        Self(
            // No way to lock again → never unlock.
            install: { Relock.available ? LockScreenInstall.load() : nil },
            hasSession: { c in PolicyEngine.shared.activeSessions.contains { $0.conversation == c } },
            isLocked: { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false },
            startBroker: { service.startBroker($0) },
            wake: {
                var id: IOPMAssertionID = 0
                if IOPMAssertionDeclareUserActivity("Other Mouse lock-screen unlock" as CFString, kIOPMUserActiveLocal, &id) == kIOReturnSuccess {
                    IOPMAssertionRelease(id)
                }
            },
            submit: { LoginWindowAX.submitEmptyPassword() },
            notify: { text in Task { @MainActor in LockScreenOverlay.notify(text) } }
        )
    }
}

/// loginwindow's lock-screen password field, through AX.
enum LoginWindowAX {
    static func submitEmptyPassword() -> Bool {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.loginwindow").first?.processIdentifier
        else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var queue = [app], i = 0
        while i < queue.count && i < 2000 {
            let el = queue[i]; i += 1
            if string(el, kAXIdentifierAttribute) == "UserPasswordTextField" || string(el, kAXSubroleAttribute) == "AXSecureTextField" {
                // Someone typed into it: that is a person, not us.
                var count: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXNumberOfCharactersAttribute as CFString, &count) == .success,
                   (count as? Int ?? 0) > 0 { return false }
                return AXUIElementPerformAction(el, kAXConfirmAction as CFString) == .success
            }
            var kids: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids) == .success { queue += (kids as? [AXUIElement]) ?? [] }
        }
        return false
    }

    static func string(_ el: AXUIElement, _ name: String) -> String? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v as? String : nil
    }
}

/// `SACLockScreenImmediate` (login.framework SPI): the same lock as ⌃⌘Q.
enum Relock {
    static let lockNow: (@convention(c) () -> Int32)? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let sym = dlsym(h, "SACLockScreenImmediate") else { return nil }
        return unsafeBitCast(sym, to: (@convention(c) () -> Int32).self)
    }()
    static var available: Bool { lockNow != nil }
    static func now() { _ = lockNow?() }
}

/// Listen-only HID tap that is live only while locked (installed) or while our cover is up. Physical =
/// not sourced by our pid.
@MainActor
enum Guardian {
    nonisolated(unsafe) static var tap: CFMachPort?

    /// True when the tap is running.
    @discardableResult
    static func setActive(_ active: Bool) -> Bool {
        if active && tap == nil {
            let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .mouseMoved]
            let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
            let callback: CGEventTapCallBack = { _, type, event, _ in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = Guardian.tap { CGEvent.tapEnable(tap: tap, enable: true) }
                } else if event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) {
                    DispatchQueue.main.async { LockScreenService.shared.physicalInput() }
                }
                return Unmanaged.passUnretained(event)
            }
            guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .listenOnly,
                                               eventsOfInterest: mask, callback: callback, userInfo: nil) else { return false }
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0), .commonModes)
            tap = port
        }
        if let tap { CGEvent.tapEnable(tap: tap, enable: active) }
        return active && tap != nil
    }
}

/// The cover over an auto-unlocked screen and short notices. Both sit above the shielding level, so they
/// also show over the lock screen where macOS allows it (Resources/lockscreen/TESTING.md checks this).
@MainActor
enum LockScreenOverlay {
    private static var cover: [NSPanel] = []
    private static var notice: NSPanel?
    static let level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)

    static func showCover(_ text: String) {
        hideCover()
        Guardian.setActive(true)
        for screen in NSScreen.screens {
            let panel = makePanel(screen.frame)
            panel.backgroundColor = NSColor.black.withAlphaComponent(0.92)
            panel.ignoresMouseEvents = false   // clicks land here, never on the desktop behind
            let label = makeLabel(text, size: 22)
            label.frame = NSRect(x: 0, y: screen.frame.height / 2 - 20, width: screen.frame.width, height: 40)
            panel.contentView?.addSubview(label)
            panel.orderFrontRegardless()
            cover.append(panel)
        }
    }

    static func hideCover() {
        cover.forEach { $0.orderOut(nil) }
        cover.removeAll()
    }

    static func notify(_ text: String) {
        FileHandle.standardError.write(Data("TCUService: \(text)\n".utf8))
        notice?.orderOut(nil)
        guard let screen = NSScreen.main else { return }
        let size = NSSize(width: 520, height: 44)
        let panel = makePanel(NSRect(x: screen.frame.midX - size.width / 2, y: screen.frame.maxY - 120, width: size.width, height: size.height))
        panel.backgroundColor = NSColor.black.withAlphaComponent(0.75)
        let label = makeLabel(text, size: 14)
        label.frame = NSRect(x: 0, y: 12, width: size.width, height: 20)
        panel.contentView?.addSubview(label)
        panel.orderFrontRegardless()
        notice = panel
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { if notice === panel { panel.orderOut(nil); notice = nil } }
    }

    private static func makePanel(_ frame: NSRect) -> NSPanel {
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = level
        panel.isOpaque = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }

    private static func makeLabel(_ text: String, size: CGFloat) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.alignment = .center
        label.textColor = .white
        label.font = .systemFont(ofSize: size, weight: .medium)
        return label
    }
}

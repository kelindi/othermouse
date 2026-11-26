import Darwin
import Foundation
import TCUPolicy
import TCUProtocol
import Security
import Testing
@testable import TCUExtras

// Lock-screen auto-unlock. Nothing here touches the real authorization database, the real
// /Library paths or the real lock screen: the installer runs against a fake `security` in a temp root.

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    var get: T { lock.withLock { value } }
    func set(_ v: T) { lock.withLock { value = v } }
}

private func coordinator(_ clock: Box<Date>) -> LockScreenCoordinator { LockScreenCoordinator(now: { clock.get }) }

// MARK: Coordinator (attempt lifecycle + guardian rule)

@Test func attemptNeedsLockArmedGuardianAndSession() {
    let clock = Box(Date())
    let c = coordinator(clock)
    #expect(c.begin(conversation: "T", hasSession: true) == .failure(.notLocked))
    c.screenLocked()
    #expect(c.begin(conversation: "T", hasSession: true) == .failure(.guardianUnarmed))
    c.guardianArmed()
    #expect(c.begin(conversation: "T", hasSession: false) == .failure(.noSession))
    guard case .success(let id) = c.begin(conversation: "T", hasSession: true) else { Issue.record("no attempt"); return }
    #expect(c.begin(conversation: "T", hasSession: true) == .failure(.attemptPending))
    #expect(c.authorize())
    #expect(!c.authorize(), "an attempt authorizes once")
    c.finish(id, unlocked: true)
    #expect(c.resolutionLog == [.consumed])
    #expect(!c.authorize())
}

@Test func noAttemptMeansNoAllow() {
    let c = coordinator(Box(Date()))
    #expect(!c.authorize())
    c.screenLocked(); c.guardianArmed()
    #expect(!c.authorize())
}

@Test func attemptExpiresAfterTenSeconds() {
    let clock = Box(Date())
    let c = coordinator(clock)
    c.screenLocked(); c.guardianArmed()
    _ = c.begin(conversation: "T", hasSession: true)
    clock.set(clock.get.addingTimeInterval(10.5))
    #expect(!c.authorize())
    #expect(c.resolutionLog == [.timedOut])
}

@Test func physicalInputPausesTheEpisodeAfterTheGrace() {
    let clock = Box(Date())
    let c = coordinator(clock)
    c.screenLocked(); c.guardianArmed()
    #expect(!c.physicalInput(), "input within 1 s of the lock is the locking gesture")
    clock.set(clock.get.addingTimeInterval(2))
    guard case .success = c.begin(conversation: "T", hasSession: true) else { Issue.record("no attempt"); return }
    #expect(c.physicalInput())
    #expect(c.resolutionLog == [.revoked])
    #expect(!c.authorize())
    #expect(c.begin(conversation: "T", hasSession: true) == .failure(.paused))
    #expect(!c.physicalInput(), "already paused")
    c.screenUnlocked(); c.screenLocked(); c.guardianArmed()
    #expect(!c.isPaused, "a new episode starts unpaused")
}

@Test func atMostThreeAttemptsPerEpisode() {
    let c = coordinator(Box(Date()))
    c.screenLocked(); c.guardianArmed()
    for _ in 0..<3 {
        guard case .success(let id) = c.begin(conversation: "T", hasSession: true) else { Issue.record("no attempt"); return }
        c.finish(id, unlocked: false)
    }
    #expect(c.begin(conversation: "T", hasSession: true) == .failure(.attemptsExhausted))
    #expect(c.resolutionLog == [.timedOut, .timedOut, .timedOut])
}

// MARK: Unlocker through the real policy gate

private struct Rig {
    let locked = Box(true)
    let clock = Box(Date())
    let submits = Box(0)
    let notices = Box<[String]>([])
    let engine: PolicyEngine
    let coordinator: LockScreenCoordinator
    let unlocker: LockScreenUnlocker

    init(installed: Bool = true, pluginAllows: Bool = true) throws {
        let target = try AppResolver.resolve("com.apple.TextEdit")
        let (locked, clock, submits, notices) = (self.locked, self.clock, self.submits, self.notices)
        let engine = PolicyEngine(environment: .init(
            permissions: { TCUPermissionsStatus(accessibility: true, screenRecording: true) },
            screenLocked: { locked.get }, resolve: { _ in target }, runningPID: { _ in 4242 }, launch: { _, _ in 4242 },
            permissionsWindowOpen: { false }, showPermissionsWindow: {}), hub: AgentActivityHub())
        let coordinator = LockScreenCoordinator(now: { clock.get })
        var env = LockScreenUnlocker.Environment(
            install: { installed ? LockScreenInstall(socketPath: "/unused") : nil },
            hasSession: { c in engine.activeSessions.contains { $0.conversation == c } },
            isLocked: { locked.get },
            startBroker: { _ in true },
            wake: {},
            // Stands in for loginwindow → SecurityAgent → plug-in → broker.
            submit: {
                submits.set(submits.get + 1)
                if pluginAllows && coordinator.authorize() { locked.set(false); coordinator.screenUnlocked() }
                return true
            },
            notify: { notices.set(notices.get + [$0]) })
        env.submitDelay = 0; env.pollInterval = 0.01; env.verificationDelay = 0.05
        let unlocker = LockScreenUnlocker(coordinator: coordinator, env: env)
        engine.screenUnlocker = { await unlocker.unlock(conversation: $0) }
        self.engine = engine; self.coordinator = coordinator; self.unlocker = unlocker
    }

    func snapshot(_ thread: String, turn: String = "t1") async throws -> RequestContext {
        try await engine.gate(typeName: ComputerUseIPCAppGetSnapshotRequest.typeName,
                              request: Data(#"{"app":"TextEdit","disableDiff":false}"#.utf8),
                              context: RequestContext(senderPID: 1, turn: TurnMetadata(threadID: thread, turnID: turn)))
    }

    /// A session for `thread` taken while unlocked, then the screen locks with the guardian armed.
    func sessionThenLock(_ thread: String) async throws {
        locked.set(false)
        _ = try await snapshot(thread)
        locked.set(true)
        coordinator.screenLocked(); coordinator.guardianArmed()
        clock.set(clock.get.addingTimeInterval(5))
    }
}

private func expectScreenLocked(_ body: () async throws -> Void) async {
    do { try await body(); Issue.record("expected -10020") } catch let e as ServiceError {
        #expect(e.code == .screenLocked)
        #expect(e.message == "The screen is locked. Computer Use cannot see or control apps until the user unlocks it.")
    } catch { Issue.record("unexpected \(error)") }
}

@Test func lockedWithoutActiveTurnIsScreenLocked() async throws {
    let rig = try Rig()
    try await rig.sessionThenLock("T")
    await expectScreenLocked { _ = try await rig.snapshot("other-thread") }
    #expect(rig.submits.get == 0)
    await rig.engine.turnEnded(threadID: "T", turnID: "t1")
    await expectScreenLocked { _ = try await rig.snapshot("T", turn: "t2") }
    #expect(rig.submits.get == 0, "turn end ended the session, so no attempt")
}

@Test func lockedDuringTurnUnlocksOnce() async throws {
    let rig = try Rig()
    try await rig.sessionThenLock("T")
    let ctx = try await rig.snapshot("T")
    #expect(ctx.app?.bundleIdentifier == "com.apple.TextEdit")
    #expect(!rig.locked.get)
    #expect(rig.submits.get == 1)
    #expect(rig.coordinator.resolutionLog == [.consumed])
    #expect(rig.unlocker.openedFor == "T")
    _ = try await rig.snapshot("T")
    #expect(rig.submits.get == 1, "already unlocked: no second attempt")
}

@Test func physicalInputBeforeTheAttemptPausesIt() async throws {
    let rig = try Rig()
    try await rig.sessionThenLock("T")
    #expect(rig.coordinator.physicalInput())
    await expectScreenLocked { _ = try await rig.snapshot("T") }
    await expectScreenLocked { _ = try await rig.snapshot("T") }
    #expect(rig.submits.get == 0)
    #expect(rig.notices.get.allSatisfy { $0 == "Automatic unlock is paused because physical input was detected." })
}

@Test func notInstalledNeverUnlocks() async throws {
    let rig = try Rig(installed: false)
    try await rig.sessionThenLock("T")
    await expectScreenLocked { _ = try await rig.snapshot("T") }
    #expect(rig.submits.get == 0)
}

@Test func pluginDenialLeavesItLockedAndCapsAttempts() async throws {
    let rig = try Rig(pluginAllows: false)
    try await rig.sessionThenLock("T")
    for _ in 0..<5 { await expectScreenLocked { _ = try await rig.snapshot("T") } }
    #expect(rig.submits.get == 3)
}

// MARK: Broker socket protocol

private func shortSocketPath() -> String { "/tmp/tcu-ls-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock" }

/// What the plug-in does, minus the signature check: one line out, one line back.
private func ask(_ path: String, _ line: String = #"{"type":"authorize"}"#) -> String? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(fd) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard ok == 0 else { return nil }
    let out = Array((line + "\n").utf8)
    _ = out.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
    var buf = [UInt8](repeating: 0, count: 256)
    let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
    return n > 0 ? String(decoding: buf[..<n], as: UTF8.self) : nil
}

@Test func brokerAnswersOneLinePerConnection() throws {
    let allow = Box(false)
    let path = shortSocketPath()
    let broker = LockScreenBroker(path: path, verifyPeer: { _ in true }, authorize: { allow.get })
    try broker.start()
    defer { broker.stop() }
    var st = stat()
    #expect(lstat(path, &st) == 0 && st.st_mode & 0o777 == 0o666)
    #expect(ask(path) == "{\"allow\":false}\n")
    allow.set(true)
    #expect(ask(path) == "{\"allow\":true}\n")
    #expect(ask(path, #"{"type":"something-else"}"#) == "{\"allow\":false}\n")
    #expect(ask(path, "not json") == "{\"allow\":false}\n")
}

@Test func brokerRefusesPeersThatAreNotSecurityAgent() throws {
    let path = shortSocketPath()
    let consulted = Box(false)
    let broker = LockScreenBroker(path: path, authorize: { consulted.set(true); return true })
    try broker.start()
    defer { broker.stop() }
    #expect(ask(path) == "{\"allow\":false}\n")
    #expect(!consulted.get, "a stranger never reaches (or consumes) an attempt")
}

@Test func brokerReplacesItsOwnStaleSocket() throws {
    let path = shortSocketPath()
    let first = LockScreenBroker(path: path, verifyPeer: { _ in true }, authorize: { true })
    try first.start()
    let second = LockScreenBroker(path: path, verifyPeer: { _ in true }, authorize: { true })
    try second.start()   // a crashed driver leaves its socket behind; the next one takes over
    defer { second.stop() }
    #expect(ask(path) == "{\"allow\":true}\n")
}

// MARK: The real plug-in binary, loaded into this process (never into SecurityAgent)

private let pluginDylib: String? = {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return ["debug", "release"].map { root.appendingPathComponent(".build/\($0)/libTCULockScreenPlugin.dylib").path }
        .first { FileManager.default.fileExists(atPath: $0) }
}()

private func ownCDHash() -> String? {
    var code: SecCode?, staticCode: SecStaticCode?, info: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code, SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
          let staticCode, SecCodeCopySigningInformation(staticCode, [], &info) == errSecSuccess,
          let data = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { return nil }
    return data.map { String(format: "%02x", $0) }.joined()
}

nonisolated(unsafe) private var recordedResult: UInt32?

@Test(.enabled(if: pluginDylib != nil, "run `swift build` first")) func pluginTrustsOnlyTheRecordedDriver() throws {
    let handle = try #require(dlopen(pluginDylib!, RTLD_NOW))
    typealias Authorize = @convention(c) (UnsafePointer<CChar>) -> Bool
    let authorize = unsafeBitCast(try #require(dlsym(handle, "tcu_lockscreen_authorize")), to: Authorize.self)
    let cdhash = try #require(ownCDHash())

    let allow = Box(true)
    let path = shortSocketPath()
    let broker = LockScreenBroker(path: path, verifyPeer: { _ in true }, authorize: { allow.get })
    try broker.start()
    defer { broker.stop() }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func config(_ hash: String, socket: String = path) throws -> String {
        let url = dir.appendingPathComponent(UUID().uuidString + ".plist")
        try (["cdhash": hash, "socketPath": socket] as NSDictionary).write(to: url)
        return url.path
    }

    #expect(authorize(try config(cdhash)), "driver with the recorded cdhash says allow")
    allow.set(false)
    #expect(!authorize(try config(cdhash)), "driver says deny")
    allow.set(true)
    #expect(!authorize(try config(String(repeating: "0", count: cdhash.count))), "someone else's code")
    #expect(!authorize(try config(cdhash, socket: path + ".missing")), "no broker")
    #expect(!authorize(dir.appendingPathComponent("absent.plist").path), "no config")
    #expect(!authorize(try config("not-hex")), "bad config")
}

@Test(.enabled(if: pluginDylib != nil, "run `swift build` first")) func pluginMechanismReportsThroughSetResult() throws {
    let handle = try #require(dlopen(pluginDylib!, RTLD_NOW))
    typealias Create = @convention(c) (UnsafeRawPointer?, UnsafeMutablePointer<OpaquePointer?>?, UnsafeMutablePointer<UnsafeRawPointer?>?) -> OSStatus
    typealias SetResult = @convention(c) (OpaquePointer?, UInt32) -> OSStatus
    typealias MechCreate = @convention(c) (OpaquePointer?, OpaquePointer?, UnsafePointer<CChar>?, UnsafeMutablePointer<OpaquePointer?>?) -> OSStatus
    typealias MechFn = @convention(c) (OpaquePointer?) -> OSStatus
    let create = unsafeBitCast(try #require(dlsym(handle, "AuthorizationPluginCreate")), to: Create.self)

    let callbacks = UnsafeMutableRawPointer.allocate(byteCount: 16, alignment: 8)
    defer { callbacks.deallocate() }
    callbacks.storeBytes(of: UInt32(4), as: UInt32.self)
    let setResult: SetResult = { _, result in recordedResult = result; return noErr }
    callbacks.storeBytes(of: setResult, toByteOffset: 8, as: SetResult.self)

    var plugin: OpaquePointer?, interface: UnsafeRawPointer?
    #expect(create(UnsafeRawPointer(callbacks), &plugin, &interface) == noErr)
    let table = try #require(interface)
    #expect(table.load(as: UInt32.self) == 0)
    let mechCreate = table.load(fromByteOffset: 16, as: MechCreate.self)
    let invoke = table.load(fromByteOffset: 24, as: MechFn.self)
    var mechanism: OpaquePointer?
    let engine = OpaquePointer(bitPattern: 0x1234)
    #expect(mechCreate(plugin, engine, "allow", &mechanism) == noErr)
    recordedResult = nil
    #expect(invoke(mechanism) == noErr)
    let installed = FileManager.default.fileExists(atPath: "/Library/Application Support/TCU/driver.plist")
    if !installed { #expect(recordedResult == 1, "kAuthorizationResultDeny when nothing is installed") }
    #expect(table.load(fromByteOffset: 40, as: MechFn.self)(mechanism) == noErr)
}

// MARK: Installer script against a fake `security` (never the real authorization database)

private let stockScreensaverRule = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
\t<key>class</key>
\t<string>rule</string>
\t<key>comment</key>
\t<string>The owner or any administrator can unlock the screensaver, set rule to "authenticate-session-owner-or-admin" to enable SecurityAgent.</string>
\t<key>created</key>
\t<real>789391331.40423095</real>
\t<key>modified</key>
\t<real>789391331.40423095</real>
\t<key>rule</key>
\t<array>
\t\t<string>use-login-window-ui</string>
\t</array>
\t<key>version</key>
\t<integer>1</integer>
</dict>
</plist>

"""

private let fakeSecurity = """
#!/bin/sh
db="$TCU_LS_TEST_ROOT/authdb"
printf '%s\\n' "$*" >> "$db/calls.log"
[ "$1" = authorizationdb ] || exit 2
case $2 in
read) [ -f "$db/$3.plist" ] || { echo "NO (-60005)" >&2; exit 1; }; cat "$db/$3.plist"; echo "YES (0)" >&2 ;;
write) if [ $# -ge 4 ]; then
         printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>class</key><string>rule</string><key>rule</key><array><string>%s</string></array></dict></plist>' "$4" > "$db/$3.plist"
       else cat > "$db/$3.plist"; fi
       echo "YES (0)" >&2 ;;
remove) rm -f "$db/$3.plist"; echo "YES (0)" >&2 ;;
*) exit 2 ;;
esac
"""

private struct Installer {
    let root: URL
    var db: URL { root.appendingPathComponent("authdb") }
    var rule: URL { db.appendingPathComponent("system.login.screensaver.plist") }
    var support: URL { root.appendingPathComponent("Library/Application Support/TCU") }
    var plugin: URL { root.appendingPathComponent("Library/Security/SecurityAgentPlugins/TCULockScreen.bundle") }
    static let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Resources/lockscreen/tcu-lockscreen.sh").path

    init(rule text: String = stockScreensaverRule) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-ls-" + UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("authdb"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("src/TCULockScreen.bundle/Contents/MacOS"), withIntermediateDirectories: true)
        try Data("plugin".utf8).write(to: root.appendingPathComponent("src/TCULockScreen.bundle/Contents/MacOS/TCULockScreen"))
        try Data(fakeSecurity.utf8).write(to: root.appendingPathComponent("security"))
        chmod(root.appendingPathComponent("security").path, 0o755)
        try Data(text.utf8).write(to: db.appendingPathComponent("system.login.screensaver.plist"))
    }

    @discardableResult
    func run(_ args: String...) throws -> (status: Int32, out: String, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [Self.script] + args
        p.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": NSTemporaryDirectory(),
                         "TCU_LS_TEST_ROOT": root.path, "TCU_LS_SECURITY": root.appendingPathComponent("security").path,
                         "TCU_LS_BUNDLE": root.appendingPathComponent("src/TCULockScreen.bundle").path,
                         "TCU_LS_CDHASH": String(repeating: "ab", count: 20)]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        try p.run()
        let o = out.fileHandleForReading.readDataToEndOfFile(), e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: o, as: UTF8.self), String(decoding: e, as: UTF8.self))
    }

    func plist(_ url: URL) -> [String: Any] { NSDictionary(contentsOf: url) as? [String: Any] ?? [:] }
    var writes: [String] {
        ((try? String(contentsOf: db.appendingPathComponent("calls.log"), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init).filter { !$0.hasPrefix("authorizationdb read") }
    }
}

@Test(.disabled(if: getuid() == 0, "the installer's test hooks are off for root")) func installRewritesRuleAndBacksUpByteForByte() throws {
    let inst = try Installer()
    defer { try? FileManager.default.removeItem(at: inst.root) }
    #expect(try inst.run("status").out == "not installed\n")
    let r = try inst.run("install")
    #expect(r.status == 0, "\(r.err)")
    #expect(try Data(contentsOf: inst.support.appendingPathComponent("screensaver-rule.backup.plist")) == Data(stockScreensaverRule.utf8))
    let rule = inst.plist(inst.rule)
    #expect(rule["class"] as? String == "rule")
    #expect(rule["rule"] as? [String] == ["com.othermouse.lockscreen.allow", "use-login-window-ui"])
    #expect(rule["k-of-n"] as? Int == 1)
    let right = inst.plist(inst.db.appendingPathComponent("com.othermouse.lockscreen.allow.plist"))
    #expect(right["class"] as? String == "evaluate-mechanisms")
    #expect(right["mechanisms"] as? [String] == ["TCULockScreen:allow"])
    #expect(right["tries"] as? Int == 1)
    let config = inst.plist(inst.support.appendingPathComponent("driver.plist"))
    #expect(config["cdhash"] as? String == String(repeating: "ab", count: 20))
    #expect(config["socketPath"] as? String == inst.support.path + "/run/lockscreen.sock")
    #expect(FileManager.default.fileExists(atPath: inst.plugin.appendingPathComponent("Contents/MacOS/TCULockScreen").path))
    var st = stat()
    #expect(stat(inst.support.appendingPathComponent("run").path, &st) == 0 && st.st_mode & 0o7777 == 0o1733)
    #expect(inst.writes == ["authorizationdb write com.othermouse.lockscreen.allow", "authorizationdb write system.login.screensaver"],
            "the right before the rule that references it")
    #expect(try inst.run("status").out == "installed\n")

    // Reinstalling keeps the original backup (it must never capture our own rule).
    #expect(try inst.run("install").status == 0)
    #expect(try Data(contentsOf: inst.support.appendingPathComponent("screensaver-rule.backup.plist")) == Data(stockScreensaverRule.utf8))
}

@Test(.disabled(if: getuid() == 0, "the installer's test hooks are off for root")) func uninstallRestoresTheBackupByteForByte() throws {
    let inst = try Installer()
    defer { try? FileManager.default.removeItem(at: inst.root) }
    #expect(try inst.run("install").status == 0)
    let r = try inst.run("uninstall")
    #expect(r.status == 0, "\(r.err)")
    #expect(r.out.hasSuffix("Stock screen-unlock behavior restored\n"))
    #expect(try Data(contentsOf: inst.rule) == Data(stockScreensaverRule.utf8), "fed to `authorizationdb write` unchanged")
    #expect(!FileManager.default.fileExists(atPath: inst.db.appendingPathComponent("com.othermouse.lockscreen.allow.plist").path))
    #expect(!FileManager.default.fileExists(atPath: inst.plugin.path))
    #expect(!FileManager.default.fileExists(atPath: inst.support.appendingPathComponent("driver.plist").path))
    #expect(try inst.run("status").out == "not installed\n")
}

@Test(.disabled(if: getuid() == 0, "the installer's test hooks are off for root")) func uninstallWithoutBackupWritesTheStockRule() throws {
    let inst = try Installer()
    defer { try? FileManager.default.removeItem(at: inst.root) }
    #expect(try inst.run("install").status == 0)
    try FileManager.default.removeItem(at: inst.support.appendingPathComponent("screensaver-rule.backup.plist"))
    let r = try inst.run("uninstall")
    #expect(r.status == 0, "\(r.err)")
    #expect(inst.plist(inst.rule)["rule"] as? [String] == ["use-login-window-ui"])
    #expect(inst.writes.contains("authorizationdb write system.login.screensaver use-login-window-ui"))
}

@Test(.disabled(if: getuid() == 0, "the installer's test hooks are off for root")) func installRefusesACustomisedRule() throws {
    let custom = stockScreensaverRule.replacingOccurrences(of: "<string>use-login-window-ui</string>",
                                                         with: "<string>authenticate-session-owner</string>\n\t\t<string>use-login-window-ui</string>")
    for text in [custom, stockScreensaverRule.replacingOccurrences(of: "<string>rule</string>", with: "<string>evaluate-mechanisms</string>")] {
        let inst = try Installer(rule: text)
        defer { try? FileManager.default.removeItem(at: inst.root) }
        let r = try inst.run("install")
        #expect(r.status != 0)
        #expect(r.err.contains("refusing to modify a customised rule"))
        #expect(inst.writes.isEmpty)
        #expect(try Data(contentsOf: inst.rule) == Data(text.utf8))
        #expect(!FileManager.default.fileExists(atPath: inst.plugin.path))
    }
}

@Test(.disabled(if: getuid() == 0, "the installer's test hooks are off for root")) func dryRunChangesNothing() throws {
    let inst = try Installer()
    defer { try? FileManager.default.removeItem(at: inst.root) }
    let r = try inst.run("--dry-run", "install")
    #expect(r.status == 0, "\(r.err)")
    #expect(r.out.contains("[dry-run] \(inst.root.path)/security authorizationdb write system.login.screensaver < "))
    #expect(r.out.contains("<string>com.othermouse.lockscreen.allow</string>"))
    #expect(inst.writes.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: inst.support.path))
    #expect(try Data(contentsOf: inst.rule) == Data(stockScreensaverRule.utf8))
    let u = try inst.run("--dry-run", "uninstall")
    #expect(u.status == 0)
    #expect(inst.writes.isEmpty)
}

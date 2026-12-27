import AppKit
import Sparkle
import ServiceManagement
import TCUProtocol

/// App lifecycle: who launched the service, pause, open at login, the move to Applications,
/// reopen, Copy Diagnostics and Uninstall.

/// How this process was started. An agent's CLI passes `--owner-pid`; Finder, a login item and
/// reopen do not.
@MainActor public enum AppLaunch {
    public static var byAgent = false
}

/// Paused: the policy gate refuses every agent action (PolicyEngine.gate). Kept in the app's defaults
/// (`com.othermouse.app`), so it survives a relaunch. Change it through `Pause`, not here.
public enum PauseState {
    static let key = "paused"
    public static let message = "Other Mouse is paused by the user. Ask them to resume it: \(Pause.hotKeyLabel) "
        + "or Resume in the Other Mouse menu."
    public static var isPaused: Bool { UserDefaults.standard.bool(forKey: key) }
    static func set(_ paused: Bool) { UserDefaults.standard.set(paused, forKey: key) }
}

/// Pause and resume, from every place that can: the global hotkey (PauseHotKey), the status menu, the Settings
/// window and opening the app (AppDelegate). Pausing stops whatever an agent is doing now and the gate refuses the
/// rest; resuming lifts every stop, so an agent mid-turn carries on without a stale refusal.
@MainActor public enum Pause {
    nonisolated public static let hotKeyLabel = "⇧⌘Esc"
    /// Posted on the main thread after every change (status menu, Settings window).
    static let didChange = Notification.Name("com.othermouse.pauseDidChange")

    static func toggle() { set(!PauseState.isPaused) }

    static func set(_ paused: Bool, engine: PolicyEngine = .shared) {
        guard paused != PauseState.isPaused else { return }
        PauseState.set(paused)
        if paused { Task { await engine.stopAgents() } } else { engine.resume() }
        if PolicyUIConfig.load().stopToast { TitleCard.shared.show(paused ? "Paused" : "Resumed") }
        StatusItemController.shared.refresh()
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}

/// "Open at Login" (SMAppService.mainApp). Turned on when onboarding completes unless its checkbox is cleared.
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ on: Bool) {
        guard on != isEnabled else { return }
        // Fails outside a signed .app (swift run); nothing to do then.
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch {
            FileHandle.standardError.write(Data("TCUService: open at login: \(error)\n".utf8))
        }
    }
}

/// `VERSION` (repo root) as the Makefile stamps it into Info.plist: `SMVersion` is the full version
/// ("0.1.0-beta.1"), `CFBundleShortVersionString` its numeric part, `CFBundleVersion` the build.
enum AppVersion {
    static var full: String? { Bundle.main.infoDictionary?["SMVersion"] as? String }
    static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0" }
    /// "0.1.0 beta" for the footer and About; "dev" outside the app bundle.
    static var label: String {
        full.map(label) ?? Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    /// "0.1.0-beta.1" → "0.1.0 beta", "0.2.0" → "0.2.0".
    static func label(_ v: String) -> String {
        let parts = v.split(separator: "-", maxSplits: 1)
        guard parts.count == 2 else { return v }
        return "\(parts[0]) \(parts[1].split(separator: ".").first ?? "")"
    }
}

/// Where the app runs from. Agent configs and the browser bridge point at the bundled CLI, so the app must live in
/// /Applications or ~/Applications, not a disk image, App Translocation or Downloads.
public enum AppLocation {
    static let home = FileManager.default.homeDirectoryForCurrentUser.path

    static func needsMove(_ bundlePath: String, home: String = home) -> Bool {
        bundlePath.hasSuffix(".app") && !bundlePath.hasPrefix("/Applications/") && !bundlePath.hasPrefix(home + "/Applications/")
    }

    /// Why agent and browser setup are off (onboarding, the permissions window); nil when the app is in Applications.
    static var installBlocked: String? {
        needsMove(Bundle.main.bundlePath) ? "Move \(PolicyStyle.productName) to Applications first, so agents can always find it." : nil
    }

    /// At a user launch from outside Applications: "Move Other Mouse to Applications?" Move copies it to /Applications
    /// (~/Applications without admin rights), trashes the old copy if it was in Downloads, relaunches from there and
    /// exits; `stop` releases the IPC socket first. Not Now carries on with agent setup disabled.
    @MainActor public static func offerMove(stop: () -> Void) {
        guard needsMove(Bundle.main.bundlePath) else { return }
        let alert = NSAlert()
        alert.messageText = "Move \(PolicyStyle.productName) to Applications?"
        alert.informativeText = "Your agents and browsers run \(PolicyStyle.productName) from where it's installed. "
            + "It can't stay in a disk image or Downloads."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            let dest = try copyToApplications(Bundle.main.bundleURL)
            stop()
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["-n", dest.path]
            try open.run()
            open.waitUntilExit()
            exit(0)
        } catch {
            let fail = NSAlert()
            fail.messageText = "Couldn't move \(PolicyStyle.productName)"
            fail.informativeText = "\(error.localizedDescription) Drag it to Applications in Finder instead."
            fail.runModal()
        }
    }

    static func copyToApplications(_ src: URL) throws -> URL {
        let fm = FileManager.default
        let original = translocatedOriginal(src) ?? src
        func place(in dir: URL) throws -> URL {
            let dest = dir.appendingPathComponent(src.lastPathComponent)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) { try fm.trashItem(at: dest, resultingItemURL: nil) }
            try fm.copyItem(at: src, to: dest)
            return dest
        }
        let dest: URL
        do { dest = try place(in: URL(fileURLWithPath: "/Applications")) } catch {
            dest = try place(in: URL(fileURLWithPath: home).appendingPathComponent("Applications"))
        }
        // The copy keeps the download's quarantine flag, which would translocate it again (Gatekeeper already passed it).
        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-dr", "com.apple.quarantine", dest.path]
        try? xattr.run()
        xattr.waitUntilExit()
        if original.path.hasPrefix(home + "/Downloads/") { try? fm.trashItem(at: original, resultingItemURL: nil) }
        return dest
    }

    /// The real location of a translocated bundle (Security's SecTranslocateCreateOriginalPathForURL, looked up at run time).
    static func translocatedOriginal(_ url: URL) -> URL? {
        guard url.path.contains("/AppTranslocation/"),
              let sec = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let sym = dlsym(sec, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        typealias Fn = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        return unsafeBitCast(sym, to: Fn.self)(url as CFURL, nil)?.takeRetainedValue() as URL?
    }
}

/// Reopen (double-clicking the running app, or `open` on it): resumes if paused, then Settings, or onboarding while
/// it is up. A launch by the user (not an agent, not the login item) resumes too.
@MainActor public final class AppDelegate: NSObject, NSApplicationDelegate {
    public static let shared = AppDelegate()

    public func applicationWillFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let loginItem = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !AppLaunch.byAgent && !loginItem { Pause.set(false) }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Pause.set(false)
        let onboarding = OnboardingWindowController.shared
        if onboarding.isOpen { onboarding.show(step: onboarding.model.step) } else { SettingsWindowController.shared.show() }
        return false
    }
}

extension TCUPolicyModule {
    /// Onboarding, Settings, permissions, or spatial delegation is open (never idle-exit then).
    @MainActor public static var windowOpen: Bool {
        SettingsWindowController.shared.isOpen || OnboardingWindowController.shared.isOpen || PermissionsWindowController.shared.isOpen || SpatialPanelController.shared.isOpen
    }
}

/// The status menu's support items.
@MainActor enum Support {
    /// SwiftPM runs TCUService out of a build directory. Sparkle would treat that directory
    /// as an application and present a modal update failure on every test launch.
    nonisolated static func supportsUpdates(_ bundleURL: URL) -> Bool {
        bundleURL.pathExtension.lowercased() == "app"
    }

    static let updater: SPUStandardUpdaterController? = {
        guard supportsUpdates(Bundle.main.bundleURL) else { return nil }
        return SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: UpdaterPolicy.shared,
                                            userDriverDelegate: nil)
    }()

    static func checkForUpdates() { updater?.checkForUpdates(nil) }

    /// What "Copy Diagnostics" writes to info.txt: versions, macOS, location, permissions and state. No secrets.
    static func info() -> String {
        let p = PermissionsWindowController.status()
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        return """
        \(PolicyStyle.productName) \(AppVersion.full ?? AppVersion.label) (build \(AppVersion.build))
        IPC \(TCUAPI.version)
        macOS \(os)
        app \(Bundle.main.bundlePath)
        accessibility \(p.accessibility ? "on" : "off")
        screen recording \(p.screenRecording ? "on" : "off")
        paused \(PauseState.isPaused)
        open at login \(LoginItem.isEnabled)
        onboarding completed \(Onboarding.isCompleted())
        launched by agent \(AppLaunch.byAgent)
        date \(ISO8601DateFormatter().string(from: Date()))

        """
    }

    /// Zips ~/Library/Logs/Other Mouse, info.txt and ~/.tcu/cli.json (paths only) into a temp folder and reveals it.
    static func copyDiagnostics() {
        let fm = FileManager.default, home = fm.homeDirectoryForCurrentUser
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let name = "Other-Mouse-Diagnostics-\(stamp)"
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = tmp.appendingPathComponent(name)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(info().utf8).write(to: dir.appendingPathComponent("info.txt"))
            for (from, to) in [("Library/Logs/\(PolicyStyle.productName)", "Logs"), (".tcu/cli.json", "cli.json")] {
                let src = home.appendingPathComponent(from)
                if fm.fileExists(atPath: src.path) { try fm.copyItem(at: src, to: dir.appendingPathComponent(to)) }
            }
            let zip = tmp.appendingPathComponent("\(name).zip")
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-c", "-k", "--keepParent", dir.path, zip.path]
            try ditto.run()
            ditto.waitUntilExit()
            ExpectedActivations.shared.expect(bundleID: "com.apple.finder", for: 5)  // the focus guard leaves it in front
            NSWorkspace.shared.activateFileViewerSelecting([zip])
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't collect diagnostics"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    /// "Uninstall…": confirm, `othermouse uninstall all --write ~ --purge`, reset this app's privacy grants, move the
    /// app to the Trash and quit.
    static func uninstall() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Uninstall \(PolicyStyle.productName)?"
        alert.informativeText = "This removes it from your agents and browsers, deletes its settings and data, "
            + "resets its permissions and moves the app to the Trash."
        alert.addButton(withTitle: "Uninstall").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let cli = Harness.CLI.load(home: home) else {
            return fail("The othermouse command-line tool wasn't found, so agent settings were left as they are.")
        }
        Task { @MainActor in
            if let error = await cli.run(["uninstall", "all", "--write", home.path, "--purge"]) { return fail(error) }
            LoginItem.set(false)
            let id = Bundle.main.bundleIdentifier ?? "com.othermouse.app"
            UserDefaults.standard.removePersistentDomain(forName: id)
            let tcc = Process()
            tcc.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            tcc.arguments = ["reset", "All", id]
            try? tcc.run()
            tcc.waitUntilExit()
            let app = Bundle.main.bundleURL
            if app.pathExtension == "app" { try? FileManager.default.trashItem(at: app, resultingItemURL: nil) }
            NSApp.terminate(nil)
        }
    }

    private static func fail(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Uninstall didn't finish"
        alert.informativeText = message
        alert.runModal()
    }
}

final class UpdaterPolicy: NSObject, SPUUpdaterDelegate {
    static let shared = UpdaterPolicy()

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard BuildIdentity.isRelease || updateCheck == .updates else {
            throw NSError(domain: "com.othermouse.updates", code: 1, userInfo: [NSLocalizedDescriptionKey: "Dev builds only check when asked."])
        }
    }
}

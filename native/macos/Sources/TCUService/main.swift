import AppKit
import TCUActions
import TCUExtras
import TCUIPC
import TCUOverlay
import TCUPerception
import TCUPolicy
import TCUProtocol
import TCUDesk
import TCUViewer

// LSUIElement daemon. Composition only; logic lives in the libraries.
if CommandLine.arguments.contains("--version") {
    print(TCUAPI.version)
    exit(0)
}

// Opt-in user-clicked Dot handoff reuses the existing typed Messages
// transport. The recipient is loaded from a private owner-only config.
MainActor.assumeIsolated {
    SpatialDotRoute.shared.install { recipient,prompt in
        try await AppleScriptMessagesTransport().send(to:.handle(recipient),text:prompt,files:[])
    }
}

if let index=CommandLine.arguments.firstIndex(of:"--spatial-visual-audit"), CommandLine.arguments.indices.contains(index+1) {
    MainActor.assumeIsolated { SpatialVisualAudit.run(out:URL(fileURLWithPath:CommandLine.arguments[index+1])) }
}

// Dedicated preview bundle cannot start the installed service's IPC, launch
// agents or request new privileges. The exact same panel is used by the
// opt-in normal status menu entry.
if CommandLine.arguments.contains("--spatial-preview") || Bundle.main.bundleIdentifier == "local.othermouse.spatial-preview" {
    MainActor.assumeIsolated { SpatialPreviewHost().run() }
}

let router = RequestRouter()
TCUPolicyModule.register(into: router)
TCUPerceptionModule.register(into: router)
TCUActionsModule.register(into: router)
TCUOverlayModule.register(into: router)
TCUViewerModule.register(into: router)
TCUExtrasModule.register(into: router)
TCUDeskModule.register(into: router)
router.gate = TCUPolicyModule.gate()
let liveSessions = LiveSessions.register(into: router) { app, turn in
    PolicyEngine.shared.canContinueLive(app: app, turn: turn)
}
// Drawing-only demo of overlay + viewer; never starts the IPC server (Tests/TCUOverlayTests/LIVE.md).
if CommandLine.arguments.contains("--overlay-demo") { MainActor.assumeIsolated { TCUViewerModule.runOverlayDemo() } }
// Live desk check from a terminal with Accessibility: `TCUService --desk-demo [/System/Applications/Calculator.app]`.
if let i = CommandLine.arguments.firstIndex(of: "--desk-demo") {
    let path = CommandLine.arguments.indices.contains(i + 1) ? CommandLine.arguments[i + 1] : "/System/Applications/Calculator.app"
    MainActor.assumeIsolated {
        TCUPolicyModule.runDeskDemo(appPath: path, setFront: TCUActionsModule.setFront,
                                    viewerCheck: { await TCUViewerModule.liveDeskCheck(pid: $0, agent: $1) })
    }
}
if let i = CommandLine.arguments.firstIndex(of: "--ui-demo") {
    let kind = CommandLine.arguments.indices.contains(i + 1) ? CommandLine.arguments[i + 1] : "all"
    MainActor.assumeIsolated {
        TCUPolicyModule.runUIDemo(kind, extra: [
            "recording": { out in if let out { RecordingControls.demoSnapshot(to: out) } },
            "glance": { TCUViewerModule.glanceDemo(out: $0) },
            "desk": { TCUViewerModule.deskDemo(out: $0) },
        ])
    }
}

// Idle exit: only when an agent launched us (`--owner-pid`); a user launch (Finder, login item, reopen)
// stays running. 10 minutes with no clients, no session, no live owner, no Record & Replay recording, no window and
// no desk (its apps' windows would have nowhere to go).
final class IdleClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    func touch() { lock.withLock { last = Date() } }
    var idleFor: TimeInterval { lock.withLock { Date().timeIntervalSince(last) } }
}
let idle = IdleClock()
let ownerPID: Int32? = CommandLine.arguments.firstIndex(of: "--owner-pid")
    .flatMap { CommandLine.arguments.indices.contains($0 + 1) ? Int32(CommandLine.arguments[$0 + 1]) : nil }
MainActor.assumeIsolated { AppLaunch.byAgent = ownerPID != nil }

let server = IPCServer(router: router)
server.onDisconnect = { id in Task { await liveSessions.disconnect(id) } }
server.onActivity = { _ in idle.touch() }
do {
    if try server.start() == .alreadyRunning {
        // `TCUService --settings`, or the user opening another copy, while one instance serves: show its window.
        if CommandLine.arguments.contains("--settings") || ownerPID == nil {
            _ = try? IPCClient.connect(launch: false).request(TCUShowSettingsRequest(), timeout: 5)
        }
        exit(0)
    }
} catch {
    FileHandle.standardError.write(Data("TCUService: \(error)\n".utf8))
    exit(1)
}

if let ownerPID {
    Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
        let (windowOpen, desks, recording) = MainActor.assumeIsolated {
            (TCUPolicyModule.windowOpen, !DeskManager.shared.isEmpty, RecordReplayService.shared.status().isRecording)
        }
        if server.clientCount > 0 || !PolicyEngine.shared.activeSessions.isEmpty || kill(ownerPID, 0) == 0
            || recording || windowOpen || desks { idle.touch() }
        if idle.idleFor >= 600 {
            MainActor.assumeIsolated { DeskManager.shared.releaseAll() }
            server.stop()
            exit(0)
        }
    }
}

// Let us set the cursor shape for background windows (overlay). Optional SPI, ignored if missing.
do {
    typealias MainConnection = @convention(c) () -> Int32
    typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    let desktop = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    let cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)
    func symbol(_ sls: String, _ cgs: String) -> UnsafeMutableRawPointer? { dlsym(desktop, sls) ?? dlsym(cg, cgs) }
    if let mainConnection = symbol("SLSMainConnectionID", "CGSMainConnectionID"),
       let setProperty = symbol("SLSSetConnectionProperty", "CGSSetConnectionProperty") {
        let cid = unsafeBitCast(mainConnection, to: MainConnection.self)()
        _ = unsafeBitCast(setProperty, to: SetProperty.self)(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
MainActor.assumeIsolated {
    app.delegate = AppDelegate.shared  // reopen shows Settings
    if ownerPID == nil { AppLocation.offerMove { server.stop() } }  // exits after a move
}
TCUPolicyModule.start(setFront: TCUActionsModule.setFront)
MainActor.assumeIsolated {
    if CommandLine.arguments.contains("--settings") {
        DispatchQueue.main.async { SettingsWindowController.shared.show() }
    }
}
app.run()

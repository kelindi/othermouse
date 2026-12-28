import AppKit
import CryptoKit
import Foundation
import Testing
@testable import TCUPolicy
import TCUOverlay
import TCUProtocol

// MARK: Resolver and policy against the real system

@Test func resolvesTextEditThreeWays() throws {
    for input in ["TextEdit", "textedit", "com.apple.TextEdit", "/System/Applications/TextEdit.app"] {
        let t = try AppResolver.resolve(input)
        #expect(t.bundleIdentifier == "com.apple.TextEdit", "\(input)")
        #expect(t.appPath == "/System/Applications/TextEdit.app", "\(input)")
        #expect(t.displayName == "TextEdit", "\(input)")
    }
}

@Test func unknownAppIsInvalid() {
    #expect(throws: ServiceError(.invalidApp,
        "Could not find an app named 'NoSuchTcuApp42'. Use cua.listApps() and pass a bundle identifier.")) {
        try AppResolver.resolve("NoSuchTcuApp42")
    }
}

@Test func policyDecisions() throws {
    let config = TCUConfig()
    #expect(AppPolicy.evaluate(try AppResolver.resolve("com.apple.Terminal"), config: config).decision == .allowed)
    #expect(!AppPolicy.isForbidden("com.anthropic.claudefordesktop"))
    #expect(AppPolicy.isForbidden("com.apple.SecurityAgent"))

    let onePassword = AppPolicy.evaluate(AppTarget(bundleIdentifier: "com.1password.1password", appPath: "/nonexistent/1Password.app",
                                                   displayName: "1Password"), config: config)
    #expect(onePassword.decision == .allowed)

    let textEdit = AppPolicy.evaluate(try AppResolver.resolve("TextEdit"), config: config)
    #expect(textEdit.decision == .allowed)

    var denied = TCUConfig()
    denied.deniedApps = ["com.apple.TextEdit"]
    #expect(AppPolicy.evaluate(try AppResolver.resolve("TextEdit"), config: denied).decision == .denied)
}

@Test func listAppsRunningFirst() {
    let apps = AppResolver.listApps()
    #expect(apps.contains { $0.bundleIdentifier == "com.apple.finder" && $0.isRunning })
    let firstStopped = apps.firstIndex { !$0.isRunning } ?? apps.count
    #expect(apps[firstStopped...].allSatisfy { !$0.isRunning })
}

@Test func listAppsOrdering() {
    func app(_ name: String, _ running: Bool, _ date: Double?, _ count: Int?) -> ComputerUseIPCDiscoveredApp {
        ComputerUseIPCDiscoveredApp(displayName: name, bundleIdentifier: name, appPath: nil,
                                    lastUsedDate: date.map(Date.init(timeIntervalSinceReferenceDate:)), useCount: count,
                                    isRunning: running, isFrontmost: false)
    }
    let sorted = AppResolver.sorted([app("e", false, nil, nil), app("d", false, 10, 1), app("c", false, 10, 5),
                                     app("b", true, nil, nil), app("a", true, 5, nil), app("f", false, 10, 5)])
    #expect(sorted.map(\.displayName) == ["a", "b", "c", "f", "d", "e"])
}

// MARK: Gate with a fake environment: no real apps, windows or TCC

private final class Flags: @unchecked Sendable {
    var permissions = TCUPermissionsStatus(accessibility: true, screenRecording: true)
    var windowShown = 0
    var hosts: [HostApp] = []
    var resumed = false
}

private func makeEngine(_ flags: Flags = Flags()) -> PolicyEngine {
    let apps = [
        "TextEdit": AppTarget(bundleIdentifier: "com.apple.TextEdit", appPath: "/System/Applications/TextEdit.app", displayName: "TextEdit"),
        "Terminal": AppTarget(bundleIdentifier: "com.apple.Terminal", appPath: "/System/Applications/Utilities/Terminal.app", displayName: "Terminal"),
        "Notes": AppTarget(bundleIdentifier: "com.apple.Notes", appPath: "/System/Applications/Notes.app", displayName: "Notes"),
    ]
    let env = PolicyEngine.Environment(
        permissions: { flags.permissions },
        screenLocked: { false },
        resolve: { name in
            guard let t = apps[name] else { throw ServiceError(.invalidApp, "nope") }
            return t
        },
        runningPID: { _ in 4242 },
        launch: { _, _ in 4242 },
        permissionsWindowOpen: { false },
        showPermissionsWindow: { flags.windowShown += 1 },
        agentHosts: { _ in flags.hosts })
    return PolicyEngine(environment: env, hub: AgentActivityHub())
}

private let getSnapshot = ComputerUseIPCAppGetSnapshotRequest.typeName
private let perform = ComputerUseIPCAppPerformActionRequest.typeName

private func gate(_ engine: PolicyEngine, _ type: String, app: String = "TextEdit", session: String = "s-1",
                  turn: String = "t1") async throws -> RequestContext {
    let ctx = RequestContext(senderPID: 1, turn: TurnMetadata(sessionID: session, turnID: turn))
    return try await engine.gate(typeName: type, request: Data(#"{"app":"\#(app)"}"#.utf8), context: ctx)
}

private func code(_ body: () async throws -> Any) async -> ServerErrorCode? {
    do { _ = try await body(); return nil } catch let e as ServiceError { return e.code } catch { return nil }
}

@Test func actionsNeedASessionInThisTurn() async throws {
    let engine = makeEngine()
    await #expect(throws: ServiceError(.noActiveSession, "You first must call `get_app_state` for 'TextEdit' in this turn.")) {
        try await gate(engine, perform)
    }
    let ctx = try await gate(engine, getSnapshot)
    #expect(ctx.app == ResolvedApp(pid: 4242, bundleIdentifier: "com.apple.TextEdit",
                                   appPath: "/System/Applications/TextEdit.app", displayName: "TextEdit", session: "s-1"))
    #expect(ctx.app?.ref.session == "s-1")
    #expect(try await gate(engine, perform).app?.pid == 4242)
    #expect(await code { try await gate(engine, perform, turn: "t2") } == .noActiveSession)
    // Non-app requests pass through untouched.
    #expect(try await engine.gate(typeName: "ComputerUseIPCListAppsRequest", request: Data("{}".utf8),
                                  context: RequestContext(senderPID: 1)).app == nil)
}

@Test func actionsWaitWhileTheUserControlsTheAppInTheViewer() async throws {
    let engine = makeEngine()
    engine.userControl = UserControl()
    engine.userControlWait = 0.3
    _ = try await gate(engine, getSnapshot)
    engine.userControl.begin(pid: 4242)
    // Reads go ahead; an action waits, and fails with a clear message when the user keeps the app.
    #expect(try await gate(engine, getSnapshot).app?.pid == 4242)
    await #expect(throws: ServiceError(.unknownError, DeskText.userIsControlling("TextEdit"))) { try await gate(engine, perform) }
    // Released while it waits: the action goes through.
    let control = engine.userControl
    Task { try? await Task.sleep(for: .milliseconds(100)); control.end() }
    engine.userControlWait = 5
    let t0 = Date()
    #expect(try await gate(engine, perform).app?.pid == 4242)
    #expect(Date().timeIntervalSince(t0) >= 0.05)
}

@Test func terminalIsAllowed() async throws {
    #expect(try await gate(makeEngine(), getSnapshot, app: "Terminal").app != nil)
}

@Test func stopAllStopsOnceThenComputerUseWorksAgain() async throws {
    let engine = makeEngine()
    let stops = Flags()
    engine.onUserStopped = { stops.windowShown += 1 }
    _ = try await gate(engine, getSnapshot)
    _ = try await gate(engine, getSnapshot, app: "Notes", session: "s-2")
    await engine.stopAgents()
    #expect(engine.activeSessions.isEmpty && stops.windowShown == 1)
    #expect(!engine.hasStoppedConversations)  // nothing to resume: the stop does not keep anything off
    // Each conversation's next request is refused once, so its agent hears about the stop.
    await #expect(throws: ServiceError(.userStoppedSession,
        "The user stopped what you were doing. Stop, and ask the user how they want to continue.")) {
        try await gate(engine, perform)
    }
    #expect(await code { try await gate(engine, getSnapshot, app: "Notes", session: "s-2") } == .userStoppedSession)
    // A stop with no agent using an app tells nobody: the sessions ended above, so these agents are idle now.
    await engine.stopAgents()
    #expect(stops.windowShown == 1)
    // After that it works again in the same turn, with no turn end and no Resume.
    #expect(try await gate(engine, getSnapshot).app != nil)
    #expect(try await gate(engine, perform).app != nil)
    #expect(try await gate(engine, getSnapshot, app: "Notes", session: "s-2").app != nil)
    #expect(try await gate(engine, getSnapshot, session: "s-3").app != nil)
}

@Test func resumeFromTheMenuLiftsEveryStop() async throws {
    let engine = makeEngine()
    let flags = Flags()
    engine.onUserResumed = { flags.resumed = true }
    _ = try await gate(engine, getSnapshot)
    await engine.stopAgents(bundleID: "com.apple.TextEdit")
    #expect(engine.hasStoppedConversations)
    engine.resume()
    #expect(flags.resumed && !engine.hasStoppedConversations)
    #expect(try await gate(engine, getSnapshot, turn: "t2").app != nil)
    #expect(try await gate(engine, getSnapshot, app: "Notes", session: "s-2").app != nil)
}

@Test func theAppHostingTheAgentIsForbidden() async throws {
    let flags = Flags()
    flags.hosts = [HostApp(bundleID: "com.apple.Notes", name: "Notes")]
    let engine = makeEngine(flags)
    await #expect(throws: ServiceError(.appNotAllowed, "Computer Use is not allowed to use 'Notes' because your agent is running in it.")) {
        try await gate(engine, getSnapshot, app: "Notes")
    }
    #expect(try await gate(engine, getSnapshot).app != nil)
    let target = AppTarget(bundleIdentifier: "com.apple.Notes", appPath: "/System/Applications/Notes.app", displayName: "Notes")
    let policy = AppPolicy.evaluate(target, config: TCUConfig(), hosts: flags.hosts)
    #expect(policy.decision == .forbidden && policy.reason?.contains("your agent is running in it") == true)
    #expect(AppPolicy.evaluate(target, config: TCUConfig()).reason == nil)
}

@Test func agentHostsWalkTheTreeToTheOutermostApp() {
    let tree: [Int32: (Int32, String)] = [
        100: (90, "/Users/x/.local/bin/node"),                                   // othermouse mcp
        90: (80, "/opt/homebrew/bin/claude"),
        80: (70, "/bin/zsh"),
        70: (60, "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)"),
        60: (1, "/Applications/Visual Studio Code.app/Contents/MacOS/Electron"),
        50: (1, "/Applications/Ghostty.app/Contents/MacOS/ghostty"),
    ]
    let apps = AgentHosts.apps(of: 100, parent: { tree[$0]?.0 }, executable: { tree[$0]?.1 }, responsible: { _ in 50 },
                               bundle: { HostApp(bundleID: ($0 as NSString).lastPathComponent, name: ($0 as NSString).lastPathComponent) })
    #expect(apps.map(\.bundleID) == ["Visual Studio Code.app", "Ghostty.app"])
    #expect(AgentHosts.outermostApp("/A/B.app/Contents/C.app/Contents/MacOS/c") == "/A/B.app")
    #expect(AgentHosts.outermostApp("/usr/bin/zsh") == nil)
    #expect(AgentHosts.label(agent: "claude-code", host: HostApp(bundleID: "g", name: "Ghostty")) == "Claude Code in Ghostty")
    #expect(AgentHosts.label(agent: nil, host: nil) == "An agent")
    #expect(AgentHosts.prettyAgent("codex-mcp-client") == "Codex" && AgentHosts.prettyAgent("my-agent") == "my-agent")
    // The live walk from this test runner finds at most real apps, never our own service.
    #expect(!AgentHosts.apps(of: getpid()).contains { $0.bundleID == "com.othermouse.app" })
}

@Test func twoAgentsCanUseOneApp() async throws {
    let engine = makeEngine()
    _ = try await gate(engine, getSnapshot)
    #expect(try await gate(engine, getSnapshot, session: "s-2").app != nil)
    #expect(try await gate(engine, perform, session: "s-2").app != nil)
    #expect(try await gate(engine, perform).app != nil)
    #expect(engine.activeSessions.count == 2)
}

@Test func stopUsingOneAppLeavesTheOthers() async throws {
    let engine = makeEngine()
    _ = try await gate(engine, getSnapshot)
    _ = try await gate(engine, getSnapshot, app: "Notes")
    await engine.stopAgents(bundleID: "com.apple.TextEdit")
    #expect(engine.activeSessions.map(\.app.bundleIdentifier) == ["com.apple.Notes"])
    #expect(await code { try await gate(engine, getSnapshot) } == .userStoppedSession)
    #expect(try await gate(engine, perform, app: "Notes").app != nil)
    #expect(await code { try await gate(engine, getSnapshot, turn: "t2") } == .userStoppedSession)
    await engine.turnEnded(threadID: "s-1", turnID: "t2")
    #expect(try await gate(engine, getSnapshot, turn: "t3").app != nil)
}

@Test func uiConfigParsesAndFallsBack() {
    var expected = PolicyUIConfig()
    expected.activeColor = "#00ff00"
    expected.stopToast = false
    #expect(PolicyUIConfig.parse(Data(##"{"ui":{"activeColor":"#00ff00","stopToast":false}}"##.utf8)) == expected)
    #expect(PolicyUIConfig.parse(Data(#"{"ui":{"activeColor":"pink","stopToast":"no"}}"#.utf8)) == PolicyUIConfig())
    #expect(PolicyUIConfig.parse(Data("nope".utf8)) == PolicyUIConfig())
}

@Test func turnEndedBlocksThatTurnOnly() async throws {
    let engine = makeEngine()
    _ = try await gate(engine, getSnapshot)
    await engine.turnEnded(threadID: "s-1", turnID: "t1")
    #expect(engine.activeSessions.isEmpty)
    await #expect(throws: ServiceError(.turnEnded, "Computer Use is unavailable because the current turn ended. "
        + "It will work again after the next user message.")) {
        try await gate(engine, getSnapshot)
    }
    #expect(try await gate(engine, getSnapshot, turn: "t2").app != nil)
    await engine.turnEnded(threadID: "*", turnID: nil)
    #expect(await code { try await gate(engine, getSnapshot, turn: "t2") } == .turnEnded)
}

@Test func missingPermissionsPendingThenNotGranted() async {
    let flags = Flags()
    flags.permissions = TCUPermissionsStatus(accessibility: false, screenRecording: true)
    let engine = makeEngine(flags)
    #expect(await code { try await gate(engine, getSnapshot) } == .permissionsPending)
    #expect(flags.windowShown == 1)
    #expect(await code { try await gate(engine, getSnapshot) } == .permissionsNotGranted)
    #expect(await code { try await gate(engine, getSnapshot, turn: "t2") } == .permissionsPending)
}

@Test func idleSessionsExpire() async throws {
    let engine = makeEngine()
    _ = try await gate(engine, getSnapshot)
    await engine.expireIdleSessions(now: Date().addingTimeInterval(601))
    #expect(engine.activeSessions.isEmpty)
}

// MARK: Settings window storage

@Test func approvalStoreReadsAStoreWrittenByAnOlderBuild() throws {
    // Older builds also kept always-allowed apps and sites and a summarizer consent; those keys are ignored, the consents survive.
    let old = Data(#"{"version":1,"apps":["com.apple.Notes"],"origins":["https://a.test"],"browserNeverAsk":true,"allowForbiddenTargets":true,"summarizer":false}"#.utf8)
    let store = ApprovalStore(backend: .memory(old))
    #expect(store.state.allowForbiddenTargets)
    try store.update { $0.allowForbiddenTargets = false }
    #expect(ApprovalStore(backend: .memory(old)).state.allowForbiddenTargets)
    #expect(!store.state.allowForbiddenTargets)
}

/// A real login-keychain item (created and deleted here) with an ACL that trusts only this test process.
@Test(.enabled(if: ProcessInfo.processInfo.environment["TCU_SKIP_KEYCHAIN_TESTS"] == nil))
func approvalStoreKeychainRoundTrip() throws {
    let service = "com.othermouse.tests.approvals.\(UUID().uuidString)"
    defer { security(["delete-generic-password", "-s", service, "-a", "approvals"]) }
    let backend = ApprovalStore.Backend.keychain(service: service)
    #expect(backend.load() == nil)
    try ApprovalStore(backend: backend).update { $0.allowForbiddenTargets = true }
    let fresh = ApprovalStore(backend: backend)
    #expect(fresh.state.allowForbiddenTargets)
}

/// An item another process made (here one any app may read) reads as empty, without a Keychain prompt.
@Test(.enabled(if: ProcessInfo.processInfo.environment["TCU_SKIP_KEYCHAIN_TESTS"] == nil))
func approvalStoreIgnoresAnItemAnyAppCanRead() throws {
    let service = "com.othermouse.tests.approvals.\(UUID().uuidString)"
    defer { security(["delete-generic-password", "-s", service, "-a", "approvals"]) }
    #expect(security(["add-generic-password", "-A", "-s", service, "-a", "approvals", "-w", #"{"version":1,"apps":["com.apple.Notes"]}"#]) == 0)
    #expect(ApprovalStore.Backend.keychain(service: service).load() == nil)
}

/// `/usr/bin/security` deletes test items without a prompt (deleting from the test process itself can prompt).
@discardableResult
private func security(_ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

// MARK: Onboarding agents

@Test func harnessDetectionAndAddedInAFakeHome() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-home-\(UUID())")
    defer { try? FileManager.default.removeItem(at: home) }
    let fm = FileManager.default
    func write(_ path: String, _ text: String) throws {
        let url = home.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    try fm.createDirectory(at: home, withIntermediateDirectories: true)
    func installed(_ h: Harness) -> Bool { h.installed(home: home, system: [], apps: { _ in nil }) }
    for h in Harness.allCases where h != .other { #expect(!installed(h) && !h.added(home: home), "\(h)") }
    #expect(installed(.other))
    // Installed: config markers, or the CLI / app in a looked-up dir.
    try write(".claude.json", #"{"numStartups":3}"#)
    try write(".local/bin/codex", "")
    try fm.createDirectory(at: home.appendingPathComponent("Applications/Cursor.app"), withIntermediateDirectories: true)
    try fm.createDirectory(at: home.appendingPathComponent(".config/opencode"), withIntermediateDirectories: true)
    for h in Harness.oneClick { #expect(installed(h) && !h.added(home: home)) }
    // Added: each config has the othermouse server (opencode as JSONC, either shape).
    try write(".claude.json", #"{"mcpServers":{"othermouse":{"command":"node"}}}"#)
    try write(".codex/config.toml", "notify = []\n\n[mcp_servers.other]\ncommand = \"x\"\n\n[mcp_servers.othermouse]\ncommand = \"node\"\n")
    try write(".cursor/mcp.json", #"{"mcpServers":{"othermouse":{"command":"node"}}}"#)
    try write(".config/opencode/opencode.jsonc", "{\n  // mine\n  \"mcp\": { \"othermouse\": { \"type\": \"local\" } }\n}")
    for h in Harness.oneClick { #expect(h.added(home: home), "\(h)") }
    try write(".config/opencode/opencode.jsonc", #"{"mcp":{"servers":{"othermouse":{}}}}"#)
    try write(".codex/config.toml", "[mcp_servers.othermouse-tools]\n")
    try write(".cursor/mcp.json", #"{"mcpServers":{"other":{}}}"#)
    #expect(Harness.opencode.added(home: home) && !Harness.codex.added(home: home) && !Harness.cursor.added(home: home))
    // cli.json: read only when both paths exist.
    #expect(Harness.CLI.load(home: home) == nil)
    try write(".tcu/cli.json", #"{"node":"/bin/sh","cli":"/bin/sh"}"#)
    #expect(Harness.CLI.load(home: home)?.node == "/bin/sh")
    try write(".tcu/cli.json", #"{"node":"/nope/node","cli":"/bin/sh"}"#)
    #expect(Harness.CLI.load(home: home) == nil)
}

@Test func promptAgentsAreDetectedByConfigDirAppOrCLI() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-home-\(UUID())")
    defer { try? FileManager.default.removeItem(at: home) }
    let fm = FileManager.default
    func write(_ path: String, _ text: String = "{}") throws {
        let url = home.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func installed(_ h: Harness) -> Bool { h.installed(home: home, system: [], apps: { _ in nil }) }
    try fm.createDirectory(at: home, withIntermediateDirectories: true)
    try write(".codeium/windsurf/mcp_config.json", #"{"mcpServers":{"other":{}}}"#)
    try write(".gemini/settings.json")
    try write(".config/amp/settings.json", #"{"amp.mcpServers":{"othermouse":{"command":"node"}}}"#)
    try write(".config/goose/config.yaml", "extensions:\n  othermouse:\n    enabled: true\n")
    try write("Library/Application Support/Claude/claude_desktop_config.json")
    try write("Library/Application Support/Cursor/User/globalStorage/rooveterinaryinc.roo-cline/settings/mcp_settings.json",
              #"{"mcpServers":{"othermouse":{}}}"#)
    try write(".local/bin/zed", "")  // the CLI
    for h in [Harness.windsurf, .gemini, .amp, .goose, .claudeDesktop, .cline, .zed] {
        #expect(installed(h), "\(h)")
    }
    #expect(!installed(.vscode))
    // Or by its app, through Launch Services.
    let vscode = Harness.vscode.installed(home: home, system: [], apps: { $0 == "com.microsoft.VSCode" ? URL(fileURLWithPath: "/x.app") : nil })
    #expect(vscode)
    // Claude.app is not Claude Code: it only lends its icon.
    let claude = Harness.claude.installed(home: home, system: [], apps: { _ in URL(fileURLWithPath: "/x.app") })
    #expect(!claude)
    #expect(Harness.claude.logoBundleIDs == ["com.anthropic.claudefordesktop"])
    // Added: the config names othermouse.
    #expect(Harness.amp.added(home: home) && Harness.goose.added(home: home) && Harness.cline.added(home: home))
    #expect(!Harness.windsurf.added(home: home) && !Harness.gemini.added(home: home) && !Harness.other.added(home: home))
}

@Test func setupPromptsCarryTheRealPathsAndAValidSnippet() throws {
    let cli = Harness.CLI(node: "/opt/my node/bin/node", cli: #"/Users/k/we"ird/cli.js"#)
    for h in Harness.allCases where !h.isOneClick {
        let p = h.setupPrompt(cli)
        #expect(p.hasPrefix("Add an MCP server named `othermouse`"), "\(h)")
        #expect(p.contains("command `/opt/my node/bin/node` with args [`/Users/k/we\"ird/cli.js`, `mcp`]"), "\(h)")
        #expect(p.contains("run `/opt/my node/bin/node /Users/k/we\"ird/cli.js turn-ended` when a turn ends"), "\(h)")
        #expect(!p.contains("placeholder"), "\(h)")
        guard let snippet = h.snippet(cli) else { #expect(h == .other); continue }
        #expect(p.contains(snippet) && p.contains("~/" + h.configFiles[0]) == (h != .cline), "\(h)")
        if h == .goose {
            #expect(snippet.contains(#"cmd: "/opt/my node/bin/node""#))
            #expect(snippet.contains(#"args: ["/Users/k/we\"ird/cli.js", "mcp"]"#))
            continue
        }
        // Valid JSON, with the server where that agent looks for it.
        let root = try #require(try JSONSerialization.jsonObject(with: Data(snippet.utf8)) as? [String: Any], "\(h)")
        let key = [Harness.zed: "context_servers", .vscode: "servers", .amp: "amp.mcpServers"][h] ?? "mcpServers"
        let server = try #require((root[key] as? [String: Any])?["othermouse"] as? [String: Any], "\(h)")
        #expect(server["command"] as? String == cli.node && server["args"] as? [String] == [cli.cli, "mcp"], "\(h)")
        #expect(!snippet.contains(#"\/"#), "\(h)")  // paths unescaped
    }
    #expect(Harness.vscode.snippet(cli)!.contains(#""type": "stdio""#) && Harness.zed.snippet(cli)!.contains(#""env": {}"#))
    // Without cli.json: placeholders, and the prompt says so.
    let p = Harness.zed.setupPrompt(nil)
    #expect(p.contains(Harness.CLI.placeholder.node!) && p.contains(Harness.CLI.placeholder.cli) && p.contains("placeholders"))
}

@Test func agentRowsSortReadyThenAddedThenMissing() {
    let rows = Harness.rows([.claude: .added, .codex: .available, .cursor: .notInstalled, .opencode: .adding,
                             .windsurf: .available, .zed: .added, .gemini: .notInstalled, .amp: .available])
    // Ready (one-click first), added, not installed (one-click only; undetected prompt agents are hidden), then Another agent.
    #expect(rows == [.codex, .opencode, .windsurf, .amp, .claude, .zed, .cursor, .other])
    #expect(Harness.rows([:]) == Harness.oneClick + [.other])
}

@Test func harnessAddRunsTheInstallerAndReportsStderr() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-home-\(UUID())")
    let script = home.appendingPathComponent("cli.sh")
    defer { try? FileManager.default.removeItem(at: home) }
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    // Stands in for `node cli.js`: echoes its arguments to a file; fails for cursor.
    try Data("echo \"$@\" > \"$(dirname \"$0\")/args\"; [ \"$2\" = cursor ] && { echo 'no cursor here' >&2; echo more >&2; exit 3; }; exit 0".utf8).write(to: script)
    let cli = Harness.CLI(node: "/bin/sh", cli: script.path)
    #expect(await Harness.codex.add(with: cli, home: home) == nil)
    #expect(try String(contentsOf: home.appendingPathComponent("args"), encoding: .utf8) == "install codex --write \(home.path)\n")
    #expect(await Harness.cursor.add(with: cli, home: home) == "no cursor here")
}

@Test func uiConfigStoresOnlyChanges() throws {
    var root: [String: Any] = ["ui": ["other": 1]]
    var ui = PolicyUIConfig()
    ui.activeColor = "#00FF00"
    ui.store(in: &root)
    #expect(NSDictionary(dictionary: root["ui"] as! [String: Any]).isEqual(to: ["other": 1, "activeColor": "#00ff00"]))
    PolicyUIConfig().store(in: &root)
    #expect(NSDictionary(dictionary: root["ui"] as! [String: Any]).isEqual(to: ["other": 1]))
    #expect(PolicyUIConfig.parse(try JSONSerialization.data(withJSONObject: ["ui": ["activeColor": "#00ff00"]])).activeColor == "#00ff00")
}

// MARK: Two-pointer state

private final class Recorder: AgentActivityObserver, @unchecked Sendable {
    let lock = NSLock()
    var events: [String] = []
    func handle(_ event: AgentActivityEvent) async { lock.withLock { events.append("\(event)".prefix { $0 != "(" }.description) } }
}

@Test func statusGlyphPerState() {
    typealias G = PolicyStyle.StatusGlyph
    let k = OverlayConfig.TrailColors()
    #expect(G.forState(nil, dark: false) == G(front: .foreground, trail: .foreground, frontHollow: false, template: true))
    #expect(G.forState(.paused, dark: true) == G(front: .foreground, trail: .foreground, frontHollow: true, template: true))
    #expect(G.forState(.acting, dark: false) == G(front: .color(Brand.violet), trail: .foreground, frontHollow: false, template: false))
    #expect(G.forState(.acting, dark: true).front == .color(Brand.violet.legible(on: .darkBar)))
    // The agent color drives the front pointer; ink is lifted on a dark bar, white darkened on a light one.
    let ink = RGBA(hex: "#0a0a0a")!, white = RGBA(hex: "#ffffff")!
    #expect(G.forState(.observing, dark: false, front: ink).front == .color(ink))
    #expect(G.forState(.observing, dark: true, front: ink).front == .color(ink.legible(on: .darkBar)))
    #expect(G.forState(.error, dark: false, front: white).front == .color(white.legible(on: .lightBar)))
    var orange = OverlayConfig()
    orange.cursor.color = RGBA(hex: "#ff8a00")
    // Orange is under 3:1 on a light bar, so it is deepened there (and kept as is on a dark one).
    #expect(G.forState(.acting, dark: false, config: orange).front == .color(RGBA(hex: "#ff8a00")!.legible(on: .lightBar)))
    #expect(G.forState(.acting, dark: true, config: orange).front == .color(RGBA(hex: "#ff8a00")!))
    #expect(G.forState(.observing, dark: false).trail == .color(k.observing))
    #expect(G.forState(.waiting, dark: true).trail == .color(k.waiting))
    #expect(G.forState(.error, dark: false).trail == .color(k.error))
    // Colored glyphs draw their foreground per menu-bar appearance; templates draw black for the system to tint.
    let acting = G.forState(.acting, dark: true)
    #expect(acting.cgColor(.foreground, dark: true) == Brand.lightFG.cgColor)
    #expect(G.forState(nil, dark: true).cgColor(.foreground, dark: true) == CGColor(gray: 0, alpha: 1))
    #expect(PolicyStyle.statusImage(nil).isTemplate && PolicyStyle.statusImage(.paused).isTemplate)
    #expect(!PolicyStyle.statusImage(.observing).isTemplate && PolicyStyle.statusImage(.acting).size == NSSize(width: 18, height: 18))
}

@Test func settingsRowsRoundTripThroughTheConfigFile() throws {
    func roundTrip(_ c: OverlayConfig) throws -> OverlayConfig {
        var root: [String: Any] = ["ui": ["stopToast": false]]
        c.store(in: &root)
        return OverlayConfig.parse(try JSONSerialization.data(withJSONObject: root))
    }
    for cursor in CursorChoice.allCases {
        for presence in OverlayConfig.Presence.allCases {
            for viewer in OverlayConfig.ViewerMode.allCases {
                var c = OverlayConfig()
                cursor.apply(to: &c)
                c.presence = presence
                c.viewer.mode = viewer
                let back = try roundTrip(c)
                #expect(CursorChoice(back) == cursor && back.presence == presence && back.viewer.mode == viewer)
            }
        }
    }
    // Agent color, trailing pointer choice and fixed color round-trip through the file.
    for (trail, color) in [(TrailChoice.state, "#ff2d95"), (.fixed, "#2f5bff")] {
        var c = OverlayConfig()
        c.cursor.color = RGBA(hex: color)
        trail.apply(to: &c)
        c.cursor.trailColor = RGBA(hex: "#ff8a00")!
        let back = try roundTrip(c)
        #expect(back.agentColor == RGBA(hex: color) && TrailChoice(back) == trail && back.cursor.trailColor == RGBA(hex: "#ff8a00"))
    }
    var session = OverlayConfig()
    session.cursor.trail = .session
    #expect(TrailChoice(session) == .state)  // config-only mode reads as "Shows state"
    // The swatches are distinct, named, and violet (the default) comes first.
    #expect(Swatches.swatches.first?.color == Brand.violet && Set(Swatches.swatches.map(\.color.hex)).count == 6)
    // Classic is shown (unchanged) for hand-set arrow/dot styles; Off keeps the style.
    var c = OverlayConfig()
    CursorChoice.classic.apply(to: &c)
    #expect(c.cursor.style == .classic && c.cursor.enabled)
    c.cursor.style = .arrow
    #expect(CursorChoice(c) == .classic)
    CursorChoice.classic.apply(to: &c)
    #expect(c.cursor.style == .arrow)
    CursorChoice.off.apply(to: &c)
    #expect(!c.cursor.enabled && c.cursor.style == .arrow && CursorChoice(c) == .off)
    CursorChoice.two.apply(to: &c)
    #expect(c.cursor.enabled && c.cursor.style == .two)
}

@Test @MainActor func consentCardIgnoresEarlyInputAndHasNoReturnDefault() {
    let shown = Date()
    #expect(!CardPanel.acceptsInput(shownAt: shown, now: shown.addingTimeInterval(0.3)))
    #expect(CardPanel.acceptsInput(shownAt: shown, now: shown.addingTimeInterval(0.61)))
    let card = ConsentPanel(title: "X", question: "?", detail: nil, allow: "Turn on")
    func buttons(_ v: NSView) -> [NSButton] { (v as? NSButton).map { [$0] } ?? v.subviews.flatMap(buttons) }
    #expect(!card.panel.canBecomeKey)  // non-activating until the user clicks it
    let all = buttons(card.panel.contentView!)
    #expect(all.map(\.title) == ["Turn on", "Don't allow"])
    #expect(all.filter { $0.keyEquivalent == "\r" }.isEmpty)  // a click, never Return
}

// MARK: Onboarding

@Test func cliJsonBothForms() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-home-\(UUID())")
    defer { try? FileManager.default.removeItem(at: home) }
    let fm = FileManager.default
    try fm.createDirectory(at: home.appendingPathComponent(".tcu"), withIntermediateDirectories: true)
    // The bundled CLI stands in as an executable script that records its arguments.
    let exe = home.appendingPathComponent("othermouse")
    try Data("#!/bin/sh\necho \"$@\" > \"$(dirname \"$0\")/args\"\n".utf8).write(to: exe)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
    let json = home.appendingPathComponent(".tcu/cli.json")

    // Bundled: {cli} only, exec'd directly; prompts use `command: <cli>, args: ["mcp"]`.
    try Data(#"{"cli":"\#(exe.path)"}"#.utf8).write(to: json)
    let bundled = try #require(Harness.CLI.load(home: home, bundled: nil))
    #expect(bundled.node == nil && bundled.command == exe.path && bundled.args(["mcp"]) == ["mcp"])
    #expect(await Harness.codex.add(with: bundled, home: home) == nil)
    #expect(try String(contentsOf: home.appendingPathComponent("args"), encoding: .utf8) == "install codex --write \(home.path)\n")
    let server = try #require((try JSONSerialization.jsonObject(with: Data(Harness.windsurf.snippet(bundled)!.utf8)) as? [String: Any])
        .flatMap { ($0["mcpServers"] as? [String: Any])?["othermouse"] as? [String: Any] })
    #expect(server["command"] as? String == exe.path && server["args"] as? [String] == ["mcp"])
    let prompt = Harness.zed.setupPrompt(bundled)
    #expect(prompt.contains("command `\(exe.path)` with args [`mcp`]") && prompt.contains("run `\(exe.path) turn-ended`"))

    // Dev: {node, cli}: `<node> <cli> …`.
    try Data(#"{"node":"/bin/sh","cli":"\#(exe.path)"}"#.utf8).write(to: json)
    let dev = try #require(Harness.CLI.load(home: home, bundled: nil))
    #expect(dev.command == "/bin/sh" && dev.args(["mcp"]) == [exe.path, "mcp"])
    #expect(await dev.run(["install", "chrome", "--write", "/h"]) == nil)
    #expect(try String(contentsOf: home.appendingPathComponent("args"), encoding: .utf8) == "install chrome --write /h\n")

    // A missing path in cli.json: fall back to the bundled CLI (first launch), else nothing.
    try Data(#"{"cli":"/nope/othermouse"}"#.utf8).write(to: json)
    #expect(Harness.CLI.load(home: home, bundled: nil) == nil)
    #expect(Harness.CLI.load(home: home, bundled: exe.path) == Harness.CLI(cli: exe.path))
    #expect(Harness.CLI.load(home: home, bundled: "/nope/othermouse") == nil)
}

@Test func onboardingStepGating() {
    let off = TCUPermissionsStatus(accessibility: true, screenRecording: false)
    let on = TCUPermissionsStatus(accessibility: true, screenRecording: true)
    #expect(!Onboarding.satisfied(.permissions, permissions: off, bridge: true))
    #expect(Onboarding.satisfied(.permissions, permissions: on, bridge: false))
    // The browser is optional: Continue never waits for the bridge.
    for s in [OnboardingStep.welcome, .agents, .browser, .tryIt] { #expect(Onboarding.satisfied(s, permissions: off, bridge: false)) }
    #expect(OnboardingStep.allCases.filter(Onboarding.skippable) == [.permissions])
    // Launch: everything the first time, Permissions when one is off later, nothing otherwise.
    #expect(Onboarding.launchStep(completed: false, permissions: on) == .welcome)
    #expect(Onboarding.launchStep(completed: true, permissions: off) == .permissions)
    #expect(Onboarding.launchStep(completed: true, permissions: on) == nil)
    // Resume after "Quit & Reopen": Permissions while one is off, else where the user got to (at least Agents).
    #expect(Onboarding.launchStep(completed: false, reached: .permissions, permissions: off) == .permissions)
    #expect(Onboarding.launchStep(completed: false, reached: .permissions, permissions: on) == .agents)
    #expect(Onboarding.launchStep(completed: false, reached: .browser, permissions: on) == .browser)
    // An agent's launch: nothing when both are on (no Welcome), Permissions when one is off.
    #expect(Onboarding.launchStep(completed: false, permissions: on, byAgent: true) == nil)
    #expect(Onboarding.launchStep(completed: false, reached: .agents, permissions: off, byAgent: true) == .permissions)
    #expect(!Onboarding.completesOnClose(at: .permissions) && Onboarding.completesOnClose(at: .agents))
    // A stale grant: still off more than 10 s after coming back from System Settings.
    let now = Date()
    #expect(!Onboarding.stale(granted: false, returnedAt: nil, now: now))
    #expect(!Onboarding.stale(granted: false, returnedAt: now.addingTimeInterval(-5), now: now))
    #expect(Onboarding.stale(granted: false, returnedAt: now.addingTimeInterval(-11), now: now))
    #expect(!Onboarding.stale(granted: true, returnedAt: now.addingTimeInterval(-60), now: now))
}

@Test func onboardingCompletionPersistsInConfig() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-config-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: url) }
    #expect(!Onboarding.isCompleted(at: url))  // first launch: no file
    try Data(#"{"overlay":{"presence":"banner"},"onboarding":{"completed":0}}"#.utf8).write(to: url)
    #expect(!Onboarding.isCompleted(at: url))  // an older version
    #expect(Onboarding.reached(at: url) == .welcome)
    try Onboarding.markReached(.agents, at: url)
    try Onboarding.markReached(.permissions, at: url)  // never moves back
    #expect(Onboarding.reached(at: url) == .agents)
    try Onboarding.markCompleted(at: url)
    #expect(Onboarding.isCompleted(at: url))
    let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    #expect((root["overlay"] as? [String: Any])?["presence"] as? String == "banner")
    #expect((root["onboarding"] as? [String: Any])?["completed"] as? Int == Onboarding.version)
}

@Test func upgradeOnlyUnmodifiedInstalledSkills() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent("tcu-skills-\(UUID())")
    defer { try? fm.removeItem(at: home) }
    let resources = home.appendingPathComponent("Resources")
    let source = resources.appendingPathComponent("cli/instructions/skill.md")
    let claude = home.appendingPathComponent(".claude/skills/othermouse/SKILL.md")
    let codex = home.appendingPathComponent(".codex/skills/othermouse/SKILL.md")
    let stock = Data("stock".utf8), custom = Data("stock + edits".utf8), current = Data("current".utf8)
    let digest = SHA256.hash(data: stock).map { String(format: "%02x", $0) }.joined()
    func upgrade() { Harness.upgradeSkills(home: home, resources: resources, previousDigest: digest) }
    for file in [source, claude, codex] {
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    try current.write(to: source)
    try stock.write(to: claude)
    upgrade()
    #expect(try Data(contentsOf: claude) == current)
    #expect(!fm.fileExists(atPath: codex.path))
    try custom.write(to: claude)
    try stock.write(to: codex)
    upgrade()
    #expect(try Data(contentsOf: claude) == custom)
    #expect(try Data(contentsOf: codex) == current)
    try fm.removeItem(at: codex)
    let linked = home.appendingPathComponent("linked.md")
    try stock.write(to: linked)
    try fm.createSymbolicLink(at: codex, withDestinationURL: linked)
    upgrade()
    #expect(try fm.destinationOfSymbolicLink(atPath: codex.path) == linked.path)
    #expect(try Data(contentsOf: linked) == stock)
}

@Test func upgradeOnlyPreviouslyInstalledBrowserScripts() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent("tcu-upgrade-\(UUID())")
    defer { try? fm.removeItem(at: home) }
    let resources = home.appendingPathComponent("Resources")
    let folder = home.appendingPathComponent(BrowserBridge.copiedExtension).deletingLastPathComponent()
    let chrome = resources.appendingPathComponent("extension")
    let firefox = resources.appendingPathComponent("cli/node_modules/@tcu/browser/firefox")
    for dir in [chrome, firefox] {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("manifest".utf8).write(to: dir.appendingPathComponent("manifest.json"))
        try Data("new".utf8).write(to: dir.appendingPathComponent("content.js"))
        try Data("load(\"cursor.js\")".utf8).write(to: dir.appendingPathComponent("background.js"))
    }
    try Data("pointer".utf8).write(to: chrome.appendingPathComponent("cursor.js"))
    BrowserBridge.upgradeBrowserScripts(home: home, resources: resources)
    #expect(!fm.fileExists(atPath: folder.path))
    for name in ["extension", "firefox"] {
        let dir = folder.appendingPathComponent(name)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("different".utf8).write(to: dir.appendingPathComponent("manifest.json"))
        try Data("old".utf8).write(to: dir.appendingPathComponent("background.js"))
        try Data("engine".utf8).write(to: dir.appendingPathComponent("selectors.js"))
        BrowserBridge.upgradeBrowserScripts(home: home, resources: resources)
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("cursor.js").path))
        try Data("manifest".utf8).write(to: dir.appendingPathComponent("manifest.json"))
        BrowserBridge.upgradeBrowserScripts(home: home, resources: resources)
        #expect(try Data(contentsOf: dir.appendingPathComponent("cursor.js")) == Data("pointer".utf8))
        #expect(try Data(contentsOf: dir.appendingPathComponent("content.js")) == Data("new".utf8))
        #expect(try Data(contentsOf: dir.appendingPathComponent("selectors.js")) == Data("engine".utf8))
        #expect(try Data(contentsOf: dir.appendingPathComponent("background.js")) == Data("load(\"cursor.js\")".utf8))
    }
}

@Test func browserBridgeDetectionInAFakeHome() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-home-\(UUID())")
    defer { try? FileManager.default.removeItem(at: home) }
    let fm = FileManager.default
    try fm.createDirectory(at: home, withIntermediateDirectories: true)
    let none: Harness.AppLookup = { _ in nil }, chromeApp: Harness.AppLookup = { $0 == "com.google.Chrome" ? URL(fileURLWithPath: "/x.app") : nil }
    #expect(!BrowserBridge.installed(home: home) && !BrowserBridge.chromeInstalled(home: home, apps: none))
    #expect(BrowserBridge.chromeInstalled(home: home, apps: chromeApp))
    let hosts = home.appendingPathComponent("Library/Application Support/Google/Chrome/NativeMessagingHosts")
    try fm.createDirectory(at: hosts, withIntermediateDirectories: true)
    #expect(BrowserBridge.chromeInstalled(home: home, apps: none) && !BrowserBridge.installed(home: home))
    // Any browser root counts (Arc here), not only Chrome's.
    let arc = home.appendingPathComponent("Library/Application Support/Arc/User Data/NativeMessagingHosts")
    try fm.createDirectory(at: arc, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: arc.appendingPathComponent("com.othermouse.browser.json"))
    #expect(BrowserBridge.installed(home: home))
    try fm.removeItem(at: arc)
    try Data("{}".utf8).write(to: hosts.appendingPathComponent("com.othermouse.browser.json"))
    #expect(BrowserBridge.installed(home: home))
    // The extension: the bundled copy when there is one, else the checkout's.
    #expect(fm.fileExists(atPath: BrowserBridge.extensionDir(resources: nil).appendingPathComponent("manifest.json").path))
    try fm.createDirectory(at: home.appendingPathComponent("extension"), withIntermediateDirectories: true)
    #expect(BrowserBridge.extensionDir(home: home, resources: home) == home.appendingPathComponent("extension"))
    // The copy `install chrome` made outside the app wins (Chrome's picker can't open an .app).
    let copied = home.appendingPathComponent(BrowserBridge.copiedExtension)
    try fm.createDirectory(at: copied, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: copied.appendingPathComponent("manifest.json"))
    #expect(BrowserBridge.extensionDir(home: home, resources: home).path == copied.path)
}

@Test func chromeProfilesReadTheExtensionFromChromesOwnFiles() throws {
    let fm = FileManager.default
    let data = fm.temporaryDirectory.appendingPathComponent("tcu-chrome-\(UUID())")
    defer { try? fm.removeItem(at: data) }
    // The id comes from the manifest's key, as in install.ts (the same id the connector allows).
    let id = try #require(ChromeProfiles.extensionID(extensionDir: BrowserBridge.extensionDir(resources: nil)))
    #expect(id == "ebamfbbpkbgbapogbmokhkfbhmlembke")
    #expect(ChromeProfiles.scan(userData: data, extensionID: id).isEmpty)  // Chrome never ran

    func write(_ path: String, _ json: String) throws {
        let url = data.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }
    try write("Local State", #"{"profile":{"last_used":"Profile 2","info_cache":{"Profile 10":{"name":"Ten"},"Profile 2":{"name":"Work"},"Default":{"name":""},"Profile 3":{"name":"Old"},"Profile 4":{"name":"Plain"}}}}"#)
    try write("Profile 2/Secure Preferences", #"{"extensions":{"settings":{"\#(id)":{"path":"/x","location":4,"disable_reasons":[]}}}}"#)
    try write("Profile 10/Secure Preferences", #"{"extensions":{"settings":{"\#(id)":{"path":"/x","disable_reasons":[1]}}}}"#)
    try write("Profile 3/Secure Preferences", #"{"extensions":{"settings":{"\#(id)":{}}}}"#)  // left after a removal
    try write("Profile 4/Preferences", #"{"extensions":{"settings":{"\#(id)":{"path":"/x","state":0}}}}"#)  // older Chrome
    let profiles = ChromeProfiles.scan(userData: data, extensionID: id)
    #expect(profiles.map(\.directory) == ["Default", "Profile 2", "Profile 3", "Profile 4", "Profile 10"])
    #expect(profiles.map(\.name) == ["Default", "Work", "Old", "Plain", "Ten"])
    #expect(profiles.map(\.state) == [.missing, .on, .missing, .off, .off])
    #expect(ChromeProfiles.lastUsed(userData: data) == "Profile 2")

    // The Settings row.
    #expect(BrowserBridge.chromeSummary(bridge: true, profiles: profiles) == (true, "Connected in Work · 1 of 5 profiles"))
    #expect(BrowserBridge.chromeSummary(bridge: false, profiles: profiles) == (false, "Connector missing"))
    let p = { (n: String, s: ChromeProfiles.State) in ChromeProfiles.Profile(directory: n, name: n, state: s) }
    #expect(BrowserBridge.chromeSummary(bridge: true, profiles: [p("A", .on), p("B", .on)]).text == "Connected in A and B")
    #expect(BrowserBridge.chromeSummary(bridge: true, profiles: [p("A", .on), p("B", .on), p("C", .on)]).text == "Connected in A and 2 more")
    #expect(BrowserBridge.chromeSummary(bridge: true, profiles: [p("A", .on), p("B", .missing)]).text == "Connected in A · 1 of 2 profiles")
    #expect(BrowserBridge.chromeSummary(bridge: true, profiles: [p("A", .off)]) == (false, "Turned off in Chrome"))
    #expect(BrowserBridge.chromeSummary(bridge: true, profiles: []) == (false, "Use your signed-in Chrome"))
}

@Test func liveHostSocketsSkipFilesNoOneListensOn() throws {
    let dir = URL(fileURLWithPath: "/tmp/tcu-sock-\(getpid())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func listen(_ name: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(dir.appendingPathComponent(name).path.utf8) + [0]) }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        Darwin.listen(fd, 1)
        return fd
    }
    let live = listen("live.sock")
    defer { close(live) }
    close(listen("stale.sock"))  // bound, then nobody listens: what a killed host leaves
    #expect(ChromeProfiles.liveHostSockets(dir: dir.path) == ["live.sock"])
}

@Test func appLocationAndVersion() {
    #expect(!AppLocation.needsMove("/Applications/Other Mouse.app", home: "/Users/u"))
    #expect(!AppLocation.needsMove("/Users/u/Applications/Other Mouse.app", home: "/Users/u"))
    #expect(AppLocation.needsMove("/Volumes/Other Mouse/Other Mouse.app", home: "/Users/u"))
    #expect(AppLocation.needsMove("/private/var/folders/x/T/AppTranslocation/ABC/d/Other Mouse.app", home: "/Users/u"))
    #expect(AppLocation.needsMove("/Users/u/Downloads/Other Mouse.app", home: "/Users/u"))
    #expect(!AppLocation.needsMove("/Users/u/src/tcu/native/macos/.build/debug", home: "/Users/u"))  // swift run: not a bundle
    #expect(AppVersion.label("0.1.0-beta.1") == "0.1.0 beta" && AppVersion.label("0.2.0") == "0.2.0")
}

@Test func testDriveFindsCalculatorButtons() {
    let tree = """
    Computer Use state (CUA App Version: 0.1.0)
    0 standard window Calculator
    \t1 text 0
    \t2 button (disabled) Description: All Clear, ID: AllClear
    \t3 button 2
    \t4 button Description: Add, ID: Add
    \t5 button Two
    \t6 button =, Help: Equals
    \t7 text Add
    """
    #expect(TestDrive.button(in: tree, named: ["All Clear"]) == "2")
    #expect(TestDrive.button(in: tree, named: ["2", "Two"]) == "3")
    #expect(TestDrive.button(in: tree, named: ["add", "+"]) == "4")
    #expect(TestDrive.button(in: tree, named: ["Equals", "="]) == "6")
    #expect(TestDrive.button(in: tree, named: ["Subtract"]) == nil)
}

// MARK: Focus guard

private func alive(_ pid: Int32) -> Bool { true }

@Test func focusGuardLeavesSharedChromeAloneWhenOnlyTheSessionIsOpen() {
    var g = FocusGuardState(agentPIDs: [20], agentBundleIDs: ["com.google.Chrome"], userApp: 10)
    // The agent may have only read Chrome. A launcher, Space switch or a missed
    // keyboard tap gives us an activation without a recognized input event.
    #expect(g.activated(pid: 20, bundleID: "com.google.Chrome", cause: .unknown, isAlive: alive) == .leave)
    #expect(g.userApp == 20)
}

@Test func focusGuardHonoursChromeDockClickAfterDockHidesDuringInput() {
    let t = Date(timeIntervalSinceReferenceDate: 1000)
    let chrome = AppRef(pid: 20, bundleIdentifier: "com.google.Chrome")
    var g = FocusGuardState(agentPIDs: [20, 30], userApp: 10)
    g.click = .init(pid: 20, time: t)
    // The pointer moved and the normal 350 ms window expired. An unrelated
    // activation cannot inherit the switch, even if it arrives first.
    #expect(g.activationCause(pid: 30, original: .action, now: t + 0.1) == .action)
    g.recordInput(chrome, now: t + 0.4)
    for original: FocusGuardState.Cause in [.unknown, .action, .intended] {
        #expect(g.activationCause(pid: 20, original: original, now: t + 0.5) == .switchApp)
    }
    let cause = g.activationCause(pid: 20, original: .unknown, now: t + 0.5)
    #expect(g.activated(pid: 20, bundleID: chrome.bundleIdentifier, cause: cause, now: t + 0.5, isAlive: alive) == .leave)
    #expect(g.userApp == 20)
    #expect(g.activationCause(pid: 20, original: .action, now: t + 0.6) == .action)
    // Chrome requested focus twice for the same Dock click in the WindowServer trace.
    #expect(g.activated(pid: 20, bundleID: chrome.bundleIdentifier, cause: .unknown, now: t + 0.55, isAlive: alive) == .leave)
}

@Test func focusGuardBoundsDockHandoffs() {
    let t = Date(timeIntervalSinceReferenceDate: 1000)
    var g = FocusGuardState(agentPIDs: [20], deskPIDs: [30], userApp: 10)
    g.click = .init(pid: nil, time: t)
    #expect(g.activationCause(pid: 20, original: .action, now: t + 0.1) == .user)
    #expect(g.activationCause(pid: 30, original: .unknown, now: t + 0.1) == .unknown)
    #expect(g.activationCause(pid: 30, original: .action, now: t + 0.1) == .action)
    g.click = .init(pid: 30, time: t)
    #expect(g.activationCause(pid: 30, original: .unknown, now: t + 0.1) == .switchApp)
    #expect(g.activationCause(pid: 30, original: .unknown, now: t + 1.1) == .unknown)
    g.forgetUser()
    #expect(g.recentClick(now: t + 0.2) == nil)
}

@Test func focusGuardSendsAnAgentsSelfActivationBack() {
    var g = FocusGuardState(agentPIDs: [20], userApp: 10)
    g.recordInput(AppRef(pid: 20, bundleIdentifier: "org.chromium.Chromium"))
    #expect(g.isActive(now: Date()))
    #expect(g.activated(pid: 20, bundleID: "org.chromium.Chromium", cause: .unknown, isAlive: alive) == .bounce(to: 10))
    #expect(g.userApp == 10)
    // The user's app coming back in front (our re-front) is just the user's app.
    #expect(g.activated(pid: 10, bundleID: "com.apple.Notes", cause: .unknown, isAlive: alive) == .leave)
    #expect(g.userApp == 10)
}

@Test func focusGuardLeavesAnAppTheUserSwitchedTo() {
    var g = FocusGuardState(agentPIDs: [20, 30], userApp: 10)
    g.recordInput(AppRef(pid: 20, bundleIdentifier: "app.one"))
    g.recordInput(AppRef(pid: 30, bundleIdentifier: "app.two"))
    #expect(g.activated(pid: 20, bundleID: nil, cause: .user, isAlive: alive) == .leave)
    #expect(g.userApp == 20)
    // Now the user's choice: another agent app taking the front goes back to it.
    #expect(g.activated(pid: 30, bundleID: nil, cause: .unknown, isAlive: alive) == .bounce(to: 20))
    // Until the user leaves it: then the new app is theirs and 20 is the agent's again.
    #expect(g.activated(pid: 10, bundleID: nil, cause: .user, isAlive: alive) == .leave)
    #expect(g.activated(pid: 20, bundleID: nil, cause: .unknown, isAlive: alive) == .bounce(to: 10))
}

@Test func focusGuardHonoursExpectedActivations() {
    let expected = ExpectedActivations()
    let t0 = Date(timeIntervalSinceReferenceDate: 1000)
    let token = expected.begin(pid: 20, .intended)
    #expect(expected.kind(pid: 20, bundleID: nil, now: t0) == .intended)
    expected.end(token, now: t0)
    #expect(expected.kind(pid: 20, bundleID: nil, now: t0 + 0.5) == .intended)  // grace: the notification trails
    #expect(expected.kind(pid: 20, bundleID: nil, now: t0 + 2) == nil)
    expected.expect(bundleID: "com.apple.calculator", for: 5, now: t0)
    #expect(expected.kind(pid: 99, bundleID: "com.apple.calculator", now: t0 + 4) == .intended)
    #expect(expected.kind(pid: 99, bundleID: "com.apple.Notes", now: t0 + 4) == nil)
    let action = expected.begin(pid: 30, .action)
    #expect(expected.kind(pid: 30, bundleID: nil) == .action)
    expected.end(action)
    #expect(expected.kind(pid: 30, bundleID: nil) == nil)  // no grace: a late steal after the action is undone

    #expect(FocusGuardState.cause(userCaused: false, expected: .intended) == .intended)
    #expect(FocusGuardState.cause(userCaused: true, expected: .action) == .user)
    #expect(FocusGuardState.cause(userCaused: false, expected: nil) == .unknown)

    var g = FocusGuardState(agentPIDs: [20, 30], userApp: 10)
    #expect(g.activated(pid: 20, bundleID: nil, cause: .intended, isAlive: alive) == .leave)
    #expect(g.userApp == 20)  // in front on purpose (AppModify, setup flows): left there
    g.userApp = 10
    #expect(g.activated(pid: 30, bundleID: nil, cause: .action, isAlive: alive) == .leave)
    #expect(g.userApp == 10)  // FocusSession re-fronts 10 itself when the action ends
}

@Test func focusGuardIgnoresOtherApps() {
    var g = FocusGuardState(agentPIDs: [20], userApp: 10)
    g.recordInput(AppRef(pid: 20, bundleIdentifier: "app.one"))
    #expect(g.activated(pid: 40, bundleID: "com.apple.Safari", cause: .unknown, isAlive: alive) == .leave)
    #expect(g.userApp == 40)
    #expect(g.activated(pid: 20, bundleID: nil, cause: .unknown, isAlive: alive) == .bounce(to: 40))
}

@Test func focusGuardWithTheUsersAppGone() {
    var g = FocusGuardState(agentPIDs: [20], userApp: 10)
    g.recordInput(AppRef(pid: 20, bundleIdentifier: "app.one"))
    #expect(g.activated(pid: 20, bundleID: nil, cause: .unknown, isAlive: { $0 != 10 }) == .leave)
    #expect(g.userApp == nil)
    #expect(g.activated(pid: 20, bundleID: nil, cause: .unknown, isAlive: alive) == .leave)  // nothing to go back to
    var empty = FocusGuardState(agentPIDs: [20])
    #expect(empty.activated(pid: 20, bundleID: nil, cause: .unknown, isAlive: alive) == .leave)
}

@Test func focusGuardCoversLaunchesAndSeveralSessionApps() {
    let now = Date(timeIntervalSinceReferenceDate: 1000)
    var g = FocusGuardState(launching: ["org.chromium.Chromium": .distantFuture], userApp: 10)
    #expect(g.isActive(now: now))
    // Not a session yet (no pid known), but launching for an agent: sent back.
    #expect(g.activated(pid: 50, bundleID: "org.chromium.Chromium", cause: .unknown, now: now, isAlive: alive) == .bounce(to: 10))
    g.launching["org.chromium.Chromium"] = now + 5
    #expect(!FocusGuardState(launching: ["x": now + 5]).isActive(now: now + 6))
    g.agentPIDs = [20, 30, 50]
    for pid: Int32 in [20, 30, 50] {
        g.recordInput(AppRef(pid: pid, bundleIdentifier: "app.\(pid)"), now: now + 10)
        #expect(g.activated(pid: pid, bundleID: nil, cause: .unknown, now: now + 10, isAlive: alive) == .bounce(to: 10))
    }
    #expect(!FocusGuardState().isActive(now: now))
}

@Test func focusGuardKeepsBouncingAtMostOncePer50ms() {
    let now = Date(timeIntervalSinceReferenceDate: 1000)
    var g = FocusGuardState(agentPIDs: [20], userApp: 10)
    // An app that repeatedly fronts itself during input is sent back each time...
    for i in 0..<10 {
        g.recordInput(AppRef(pid: 20, bundleIdentifier: "app.one"), now: now + Double(i) * 0.06)
        #expect(g.activated(pid: 20, bundleID: nil, cause: .unknown, now: now + Double(i) * 0.06, isAlive: alive) == .bounce(to: 10))
    }
    // ...but not more often than every 50 ms: the guard looks again when the interval is over.
    let t = now + 0.54 + 0.01
    guard case .retry(let after) = g.activated(pid: 20, bundleID: nil, cause: .unknown, now: t, isAlive: alive) else {
        Issue.record("expected a retry"); return
    }
    #expect(abs(after - 0.04) < 0.0001)
    #expect(g.activated(pid: 20, bundleID: nil, cause: .unknown, now: t + after, isAlive: alive) == .bounce(to: 10))
    // A user switch takes priority even during input.
    g.recordInput(AppRef(pid: 20, bundleIdentifier: "app.one"), now: t + 1)
    #expect(g.activated(pid: 20, bundleID: nil, cause: .user, now: t + 1, isAlive: alive) == .leave)
    #expect(g.userApp == 20)
}

@Test func focusGuardCountsAnAppsOtherProcessesAsTheAgents() {
    var g = FocusGuardState(agentPIDs: [20], agentBundleIDs: ["com.google.Chrome"], userApp: 10)
    g.recordInput(AppRef(pid: 20, bundleIdentifier: "com.google.Chrome"))
    // A second process with the session app's bundle id (a helper, a relaunched instance).
    #expect(g.activated(pid: 21, bundleID: "com.google.Chrome", cause: .unknown, isAlive: alive) == .bounce(to: 10))
    #expect(g.activated(pid: 22, bundleID: "com.google.Chrome.helper", cause: .unknown, isAlive: alive) == .leave)
    #expect(g.userApp == 22)  // another app: the user's
}

@Test func focusGuardStopsRepairingSharedAppFocusAfterInput() {
    let t = Date(timeIntervalSinceReferenceDate: 2000)
    let chrome = AppRef(pid: 20, bundleIdentifier: "com.google.Chrome")
    var g = FocusGuardState(agentPIDs: [20, 30], userApp: 10)
    g.recordInput(chrome, now: t)
    #expect(g.activated(pid: 20, bundleID: chrome.bundleIdentifier, cause: .unknown, now: t + 0.1, isAlive: alive) == .bounce(to: 10))
    g.recordInput(AppRef(pid: 30, bundleIdentifier: "org.mozilla.firefox"), now: t + 1)
    #expect(g.activated(pid: 20, bundleID: chrome.bundleIdentifier, cause: .unknown, now: t + 1, isAlive: alive) == .leave)
    #expect(g.userApp == 20)
    g.agentPIDs = [20]
    g.agentPIDs = [20, 30]
    #expect(g.activated(pid: 30, bundleID: "org.mozilla.firefox", cause: .unknown, now: t + 1.1, isAlive: alive) == .leave)
}

@Test func focusGuardBringsADeskAppHereOnlyOnADeliberateSwitch() {
    var g = FocusGuardState(agentPIDs: [20], deskPIDs: [20], userApp: 10)
    #expect(g.activated(pid: 20, bundleID: "com.google.Chrome", cause: .switchApp, isAlive: alive) == .bringHere)
    g.deskPIDs = []
    #expect(g.activated(pid: 20, bundleID: "com.google.Chrome", cause: .switchApp, isAlive: alive) == .leave)
    #expect(g.userApp == 20)
}

@Test func focusGuardUserSwitchSupersedesOnlyPendingFocusRepairs() {
    let scopes = ExpectedActivations()
    let active = scopes.begin(pid: 20, .action)
    let fallback = scopes.begin(pid: 20, .intended)
    let unrelated = scopes.begin(pid: 30, .action)
    scopes.userSelected(pid: 20)
    #expect(scopes.handedOff(active) && scopes.handedOff(fallback))
    #expect(!scopes.handedOff(unrelated))
    #expect(!scopes.handedOff(scopes.begin(pid: 20, .action)))
}

@Test func focusGuardKeepsUnrequestedDeskActivationsInTheBackground() {
    let now = Date(timeIntervalSinceReferenceDate: 1000)
    var g = FocusGuardState(deskPIDs: [30], userApp: 10)
    #expect(g.isActive(now: now))  // no session needed: desk apps outlive turns
    // Even when it looks like the user switched to it (its windows are not on their display).
    #expect(g.activated(pid: 30, bundleID: nil, cause: .user, now: now, isAlive: alive) == .bounce(to: 10))
    #expect(g.userApp == 10)
    #expect(g.activated(pid: 30, bundleID: nil, cause: .unknown, now: now + 1, isAlive: alive) == .bounce(to: 10))
    // The product's own short scopes are left alone (activation fallback, an action's FocusSession).
    #expect(g.activated(pid: 30, bundleID: nil, cause: .intended, now: now + 2, isAlive: alive) == .leave)
    #expect(g.activated(pid: 30, bundleID: nil, cause: .action, now: now + 3, isAlive: alive) == .leave)
    #expect(g.userApp == 10)
    // No user app on record (or it quit): still sent away; the caller picks the app on top of the user's display.
    var lone = FocusGuardState(deskPIDs: [30])
    #expect(lone.activated(pid: 30, bundleID: nil, cause: .unknown, now: now, isAlive: alive) == .bounce(to: nil))
    var gone = FocusGuardState(deskPIDs: [30], userApp: 10)
    #expect(gone.activated(pid: 30, bundleID: nil, cause: .unknown, now: now, isAlive: { $0 != 10 }) == .bounce(to: nil))
    // Brought here: no longer a desk app.
    g.deskPIDs = []
    #expect(g.activated(pid: 30, bundleID: nil, cause: .user, now: now + 4, isAlive: alive) == .leave)
}

@Test func focusGuardUserCausedHeuristic() {
    func cause(click: Double = 9, onApp: Bool = false, key: Double = 9, tab: Double = 9) -> FocusGuardState.Cause {
        FocusGuardState.classify(sinceClick: click, clickOnApp: onApp, sinceAppSwitch: tab,
                                 sinceSwitchKey: key, expected: nil)
    }
    #expect(cause(click: 0.1, onApp: true) == .switchApp)
    #expect(cause(click: 0.1) == .unknown)
    #expect(cause(click: 2, onApp: true) == .unknown)
    #expect(cause(key: 0.2) == .user)  // ambiguous shortcut, insufficient to pull a desk window
    #expect(cause(tab: 0.5) == .switchApp)
    #expect(cause(tab: 1.0) == .unknown)
    #expect(cause() == .unknown)
}

// MARK: Desks

/// Launches through the gate: only for an app that is not running, with the conversation whose desk it goes to.
@Test func gateLaunchesOnlyWhatIsNotRunningForItsConversation() async throws {
    final class Launches: @unchecked Sendable { var list: [String] = []; var running = false }
    let launches = Launches()
    let target = AppTarget(bundleIdentifier: "com.apple.calculator", appPath: "/System/Applications/Calculator.app",
                           displayName: "Calculator")
    let env = PolicyEngine.Environment(
        permissions: { TCUPermissionsStatus(accessibility: true, screenRecording: true) }, screenLocked: { false },
        resolve: { _ in target }, runningPID: { _ in launches.running ? 77 : nil },
        launch: { t, conversation in launches.list.append("\(t.bundleIdentifier) \(conversation)"); launches.running = true; return 77 },
        permissionsWindowOpen: { false }, showPermissionsWindow: {})
    let engine = PolicyEngine(environment: env, hub: AgentActivityHub())
    let ctx = RequestContext(senderPID: 1, turn: TurnMetadata(threadID: "thread-9", turnID: "t1"))
    let req = Data(#"{"app":"Calculator"}"#.utf8)
    _ = try await engine.gate(typeName: ComputerUseIPCAppGetSnapshotRequest.typeName, request: req, context: ctx)
    _ = try await engine.gate(typeName: ComputerUseIPCAppGetSnapshotRequest.typeName, request: req, context: ctx)
    #expect(launches.list == ["com.apple.calculator thread-9"])  // the second call finds it running
}

@Test func desksConfigKeyIsOffByDefault() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-desks-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("config.json")
    #expect(!TCUConfig.load(from: url).desksEnabled)
    try Data(#"{"\#(DeskText.configKey)":{"enabled":true},"computerUse":{"enabled":true}}"#.utf8).write(to: url)
    #expect(TCUConfig.load(from: url).desksEnabled)
    try Data(#"{"\#(DeskText.configKey)":{}}"#.utf8).write(to: url)
    #expect(!TCUConfig.load(from: url).desksEnabled)
}

@MainActor @Test func chromeFilesWatcherSeesChromesAtomicWrites() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-chrome-watch-\(UUID())").resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("Profile 1"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    var changes = 0
    let watcher = ChromeFilesWatcher(userData: dir) { changes += 1 }
    try await Task.sleep(for: .milliseconds(300))
    try Data("x".utf8).write(to: dir.appendingPathComponent("Profile 1/Cache.bin"))  // not a preferences file
    try await Task.sleep(for: .seconds(1))
    #expect(changes == 0)
    try Data("{}".utf8).write(to: dir.appendingPathComponent("Profile 1/Secure Preferences"), options: .atomic)  // temp + rename
    for _ in 0..<30 where changes == 0 { try await Task.sleep(for: .milliseconds(100)) }
    #expect(changes > 0)
    _ = watcher
}

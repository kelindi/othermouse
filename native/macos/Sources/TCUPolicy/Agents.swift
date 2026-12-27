import AppKit
import Foundation

/// The agents onboarding lists. The first four are one click: adding runs the TS installer
/// (`tcu install <harness> --write <home>`), which owns all config merging. The rest get a setup prompt to paste into
/// the agent (`setupPrompt`), listed only when detected; `other` ("Another agent") is always there. Detection is file
/// checks and Launch Services lookups only.
enum Harness: String, CaseIterable, Identifiable, Sendable {
    case claude, codex, cursor, opencode
    case claudeDesktop = "claude-desktop", windsurf, zed, vscode, gemini, amp, goose, cline
    case other
    var id: Self { self }

    static let oneClick: [Harness] = [.claude, .codex, .cursor, .opencode]
    var isOneClick: Bool { Self.oneClick.contains(self) }

    var title: String {
        switch self {
        case .claude: "Claude Code"; case .codex: "Codex"; case .cursor: "Cursor"; case .opencode: "opencode"
        case .claudeDesktop: "Claude Desktop"; case .windsurf: "Windsurf"; case .zed: "Zed"; case .vscode: "VS Code"
        case .gemini: "Gemini CLI"; case .amp: "Amp"; case .goose: "Goose"; case .cline: "Cline / Roo Code"
        case .other: "Another agent"
        }
    }

    /// Home-relative paths whose presence means it is installed.
    private var markers: [String] {
        let storage = ["Code", "Cursor"].flatMap { app in
            ["saoudrizwan.claude-dev", "rooveterinaryinc.roo-cline"].map { "Library/Application Support/\(app)/User/globalStorage/\($0)" }
        }
        switch self {
        case .claude: return [".claude.json"]; case .codex: return [".codex"]; case .cursor: return [".cursor"]
        case .opencode: return [".config/opencode"]; case .claudeDesktop: return ["Library/Application Support/Claude"]
        case .windsurf: return [".codeium/windsurf"]; case .zed: return [".config/zed"]
        case .vscode: return ["Library/Application Support/Code"]; case .gemini: return [".gemini"]
        case .amp: return [".config/amp"]; case .goose: return [".config/goose"]
        case .cline: return storage  // globalStorage appears once the extension has run; extension dirs not scanned
        case .other: return []
        }
    }
    /// Its CLIs or app bundles, looked up in `systemDirs` and a few home-relative dirs.
    private var programs: [String] {
        switch self {
        case .claude: ["claude"]; case .codex: ["codex"]; case .cursor: ["Cursor.app"]; case .opencode: ["opencode"]
        case .claudeDesktop: ["Claude.app"]; case .windsurf: ["Windsurf.app"]; case .zed: ["Zed.app", "zed"]
        case .vscode: ["Visual Studio Code.app", "code"]; case .gemini: ["gemini"]; case .amp: ["amp"]
        case .goose: ["goose", "Goose.app"]; case .cline, .other: []
        }
    }
    /// Apps that are this agent: detection and logo.
    private var bundleIDs: [String] {
        switch self {
        case .codex: ["com.openai.codex"]; case .cursor: ["com.todesktop.230313mzl4w4u92"]; case .opencode: ["ai.opencode.desktop"]
        case .claudeDesktop: ["com.anthropic.claudefordesktop"]; case .windsurf: ["com.exafunction.windsurf"]
        case .zed: ["dev.zed.Zed", "dev.zed.Zed-Preview"]; case .vscode: ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"]
        case .goose: ["com.block.goose"]; case .claude, .gemini, .amp, .cline, .other: []
        }
    }
    /// Use only the agent's own application, never a logo fallback.
    func spatialApplicationURL(apps:AppLookup = launchServices) -> URL? {
        bundleIDs.lazy.compactMap(apps).first
    }
    /// First-party interactive CLI executables known to support an initial
    /// prompt. No PATH search, package install, or fallback to a different app.
    func spatialCLI(home:URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        let candidates:[URL]
        switch self {
        case .claude: candidates = [home.appendingPathComponent(".local/bin/claude"),URL(fileURLWithPath:"/opt/homebrew/bin/claude"),URL(fileURLWithPath:"/usr/local/bin/claude")]
        case .codex:
            candidates = [home.appendingPathComponent(".local/bin/codex"),URL(fileURLWithPath:"/opt/homebrew/bin/codex"),URL(fileURLWithPath:"/usr/local/bin/codex")] +
            ["com.openai.codex","com.openai.chat"].compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier:$0) }.flatMap { app in
                ["Contents/Resources/codex-cli/bin/codex","Contents/Resources/bin/codex","Contents/Resources/codex"].map { app.appendingPathComponent($0) }
            }
        default: return nil
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath:$0.path) }
    }

    /// Where its logo comes from: its own app, else its maker's app (Claude Code wears Claude's icon).
    var logoBundleIDs: [String] {
        bundleIDs + (self == .claude ? ["com.anthropic.claudefordesktop"] : self == .codex ? ["com.openai.chat"] : [])
    }
    /// The tile's letters when no app icon is on this Mac.
    var monogram: String {
        switch self {
        case .claude: "CC"; case .codex: "Cx"; case .cursor: "Cu"; case .opencode: "oc"; case .claudeDesktop: "C"
        case .windsurf: "W"; case .zed: "Z"; case .vscode: "VS"; case .gemini: "G"; case .amp: "A"; case .goose: "Go"
        case .cline: "Cl"; case .other: "+"
        }
    }

    static let systemDirs = ["/opt/homebrew/bin", "/usr/local/bin", "/Applications"]
    typealias AppLookup = @Sendable (String) -> URL?
    static let launchServices: AppLookup = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }

    /// Its app icon from this Mac, if any.
    @MainActor func logo(_ apps: AppLookup = launchServices) -> NSImage? {
        logoBundleIDs.lazy.compactMap(apps).first.map { NSWorkspace.shared.icon(forFile: $0.path) }
    }

    func installed(home: URL, system: [String] = systemDirs, apps: AppLookup = launchServices) -> Bool {
        if self == .other { return true }
        let fm = FileManager.default
        if markers.contains(where: { fm.fileExists(atPath: home.appendingPathComponent($0).path) }) { return true }
        let dirs = system + [".local/bin", ".claude/local", ".opencode/bin", "Applications"].map { home.appendingPathComponent($0).path }
        if programs.contains(where: { p in dirs.contains { fm.fileExists(atPath: "\($0)/\(p)") } }) { return true }
        return bundleIDs.contains { apps($0) != nil }
    }

    /// Its config already has the `othermouse` MCP server.
    func added(home: URL) -> Bool {
        func json(_ path: String) -> [String: Any]? {
            guard let data = FileManager.default.contents(atPath: home.appendingPathComponent(path).path) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data, options: .json5Allowed)) as? [String: Any]  // JSONC too
        }
        func has(_ o: Any?) -> Bool { (o as? [String: Any])?["othermouse"] != nil }
        switch self {
        case .claude: return has(json(".claude.json")?["mcpServers"])
        case .cursor: return has(json(".cursor/mcp.json")?["mcpServers"])
        case .opencode:
            return [".config/opencode/opencode.json", ".config/opencode/opencode.jsonc"].contains {
                let mcp = json($0)?["mcp"] as? [String: Any]
                return has(mcp) || has(mcp?["servers"])
            }
        case .codex:
            let toml = (try? String(contentsOf: home.appendingPathComponent(".codex/config.toml"), encoding: .utf8)) ?? ""
            return toml.split(separator: "\n").contains {
                let l = $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\"", with: "")
                return l.hasPrefix("[mcp_servers.othermouse]")
            }
        default:
            // A substring check: these files are the user's and their formats drift (JSONC, YAML).
            return configFiles.contains {
                ((try? String(contentsOf: home.appendingPathComponent($0), encoding: .utf8)) ?? "").contains("othermouse")
            }
        }
    }

    /// The `tcu` CLI as the TS side records it in `~/.tcu/cli.json` whenever it runs `mcp`, `service` or `install`:
    /// `{node, cli}` in a dev checkout (`<node> <cli> …`), `{cli}` alone when bundled (`cli` is the app's own
    /// `Contents/MacOS/othermouse`, run directly).
    struct CLI: Decodable, Equatable, Sendable {
        var node: String?
        var cli: String

        /// What to exec, and the arguments that come before the subcommand.
        var command: String { node ?? cli }
        func args(_ sub: [String]) -> [String] { node == nil ? sub : [cli] + sub }
        /// One shell-ish line for prompts (`<node> <cli> turn-ended`).
        func line(_ sub: [String]) -> String { ([command] + args(sub)).joined(separator: " ") }

        /// Stand-ins for the prompts when there is no cli.json yet.
        static let placeholder = CLI(node: "/path/to/node", cli: "/path/to/othermouse/packages/repl/dist/cli.js")
        /// The bundled CLI next to this executable, when running inside Other Mouse.app.
        static let bundled: String? = Bundle.main.executableURL.map {
            $0.deletingLastPathComponent().appendingPathComponent("othermouse").path
        }

        /// cli.json when every path in it exists, else the bundled CLI when it exists (first launch, before the CLI
        /// has run once), else nil.
        static func load(home: URL, bundled: String? = bundled) -> CLI? {
            let fm = FileManager.default
            if let data = fm.contents(atPath: home.appendingPathComponent(".tcu/cli.json").path),
               let c = try? JSONDecoder().decode(CLI.self, from: data),
               fm.fileExists(atPath: c.cli), c.node.map(fm.fileExists) ?? true { return c }
            return bundled.flatMap { fm.isExecutableFile(atPath: $0) ? CLI(cli: $0) : nil }
        }

        /// Runs the CLI with `sub` off the main thread. Nil on success, else the first line of stderr (or the exit status).
        func run(_ sub: [String]) async -> String? {
            let exe = command, args = args(sub)
            return await Task.detached {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                let err = Pipe()
                p.standardError = err
                p.standardOutput = FileHandle.nullDevice
                do { try p.run() } catch { return "\(error.localizedDescription)" }
                let data = err.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                guard p.terminationStatus != 0 else { return nil }
                let line = String(decoding: data, as: UTF8.self).split(separator: "\n").first.map(String.init)
                return line ?? "exited with status \(p.terminationStatus)"
            }.value
        }
    }

    /// Runs `tcu install <harness> --write <home>` (see `CLI.run`).
    func add(with cli: CLI, home: URL) async -> String? {
        await cli.run(["install", rawValue, "--write", home.path])
    }

    // MARK: Setup prompts (the agents without one-click install)

    /// Home-relative files where it keeps MCP servers (the first is the one the prompt names).
    var configFiles: [String] {
        switch self {
        case .claudeDesktop: ["Library/Application Support/Claude/claude_desktop_config.json"]
        case .windsurf: [".codeium/windsurf/mcp_config.json"]
        case .zed: [".config/zed/settings.json"]
        case .vscode: ["Library/Application Support/Code/User/mcp.json"]
        case .gemini: [".gemini/settings.json"]
        case .amp: [".config/amp/settings.json"]
        case .goose: [".config/goose/config.yaml"]
        case .cline:
            ["Code", "Cursor"].flatMap { app in
                ["saoudrizwan.claude-dev/settings/cline_mcp_settings.json", "rooveterinaryinc.roo-cline/settings/mcp_settings.json"]
                    .map { "Library/Application Support/\(app)/User/globalStorage/\($0)" }
            }
        default: []
        }
    }

    /// The entry for Other Mouse in its config's own format (JSON, or YAML for Goose); nil when it has none.
    func snippet(_ c: CLI) -> String? {
        let args = c.args(["mcp"])
        let stdio: [String: Any] = ["command": c.command, "args": args]
        func json(_ o: [String: Any]) -> String {
            let data = try! JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\" : ", with: "\": ")
                .replacingOccurrences(of: #"\{\s+\}"#, with: "{}", options: .regularExpression)
        }
        switch self {
        case .claudeDesktop, .windsurf, .gemini, .cline: return json(["mcpServers": ["othermouse": stdio]])
        case .zed: return json(["context_servers": ["othermouse": stdio.merging(["env": [String: String]()]) { a, _ in a }]])
        case .vscode: return json(["servers": ["othermouse": stdio.merging(["type": "stdio"]) { a, _ in a }]])
        case .amp: return json(["amp.mcpServers": ["othermouse": stdio]])
        case .goose:
            let q = { (s: String) in  // a JSON string is a YAML flow scalar
                let e = JSONEncoder()
                e.outputFormatting = .withoutEscapingSlashes
                return String(decoding: try! e.encode(s), as: UTF8.self)
            }
            return """
            extensions:
              othermouse:
                name: othermouse
                type: stdio
                enabled: true
                cmd: \(q(c.command))
                args: [\(args.map(q).joined(separator: ", "))]
                timeout: 300
            """
        default: return nil
        }
    }

    /// What "Copy prompt" puts on the clipboard: a self-contained request the agent can act on, then (when its config
    /// format is known) where the entry goes and the entry itself. Without cli.json the paths are placeholders, said so.
    func setupPrompt(_ cli: CLI?) -> String {
        let c = cli ?? .placeholder
        var p = """
        Add an MCP server named `othermouse` to your configuration. It is a stdio server: command `\(c.command)` with \
        args [\(c.args(["mcp"]).map { "`\($0)`" }.joined(separator: ", "))]. If you support turn-end hooks, run \
        `\(c.line(["turn-ended"]))` when a turn ends. \
        Then confirm it's connected and list its tools.
        """
        if let snippet = snippet(c), let file = configFiles.first {
            let fence = self == .goose ? "yaml" : "json"
            let place = self == .cline ? "its MCP settings (MCP Servers → Configure)" : "~/\(file)"
            p += "\n\n\(title) keeps MCP servers in \(place). Merge this in, keeping what is already there:\n\n```\(fence)\n\(snippet)\n```"
        }
        if cli == nil {
            p += "\n\nThe two paths are placeholders: use the output of `which node`, and packages/repl/dist/cli.js in the Other Mouse checkout."
        }
        return p
    }

    // MARK: Order

    /// Shared read-only discovery for settings and the spatial destination menu.
    static func detectedStates(home: URL, system: [String] = systemDirs, apps: AppLookup = launchServices) -> [Harness: AgentStatus] {
        Dictionary(uniqueKeysWithValues: allCases.map { h in
            (h, h.added(home:home) ? .added : h.installed(home:home,system:system,apps:apps) ? .available : .notInstalled)
        })
    }

    /// Classify a recipient by verified executable ancestry or host bundle,
    /// never by a model label (GPT or Claude can run in many different hosts).
    static func spatialHost(bundleIDs identities: [String], executables: [String]) -> Harness {
        let cli: [(String,Harness)] = [("claude",.claude),("codex",.codex),("opencode",.opencode),("gemini",.gemini),("amp",.amp),("goose",.goose)]
        if let pair = cli.first(where: { executables.contains($0.0) }) { return pair.1 }
        return allCases.first(where: { h in h.bundleIDs.contains(where: { identities.contains($0) }) }) ?? .other
    }

    static func spatialHost(pid: Int32) -> Harness {
        var p = pid
        var names: [String] = []
        var seen = Set<Int32>()
        for _ in 0..<32 {
            guard p > 1, seen.insert(p).inserted else { break }
            if let name = AgentHosts.executablePath(p) { names.append(URL(fileURLWithPath:name).lastPathComponent.lowercased()) }
            guard let parent = AgentHosts.parentPID(p) else { break }; p = parent
        }
        return spatialHost(bundleIDs:AgentHosts.apps(of:pid).map(\.bundleID),executables:names)
    }

    /// The rows to show, in order: installed and not added first, then added, then not installed (one-click only; the
    /// prompt-only agents show when detected), one-click before prompt within each, and "Another agent" last.
    static func rows(_ states: [Harness: AgentStatus]) -> [Harness] {
        func rank(_ s: AgentStatus) -> Int { switch s { case .available, .adding: 0; case .added: 1; case .notInstalled: 2 } }
        let shown = allCases.filter { $0 != .other && ($0.isOneClick || (states[$0] ?? .notInstalled) != .notInstalled) }
        let order = shown.enumerated().sorted {
            let a = (rank(states[$0.element] ?? .notInstalled), $0.element.isOneClick ? 0 : 1, $0.offset)
            let b = (rank(states[$1.element] ?? .notInstalled), $1.element.isOneClick ? 0 : 1, $1.offset)
            return a < b
        }
        return order.map(\.element) + [.other]
    }
}

enum AgentStatus: Equatable, Sendable { case notInstalled, available, adding, added }

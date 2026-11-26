import AppKit
import Darwin

/// An app that hosts an agent: the terminal, editor or desktop app the MCP host runs under.
public struct HostApp: Sendable, Equatable {
    public var bundleID: String
    public var name: String
    public init(bundleID: String, name: String) { self.bundleID = bundleID; self.name = name }
}

/// Which apps host a process: the outermost `.app` around each ancestor's executable (nearest first, so a VS Code
/// terminal names VS Code, not its helper), then the app macOS holds responsible for it (survives tmux and other
/// daemonized parents). Our own bundle is skipped. The gate forbids every one of them for that sender.
public enum AgentHosts {
    public static func apps(of pid: Int32,
                            parent: (Int32) -> Int32? = parentPID,
                            executable: (Int32) -> String? = executablePath,
                            responsible: (Int32) -> Int32? = responsiblePID,
                            bundle: (String) -> HostApp? = hostApp) -> [HostApp] {
        var pids: [Int32] = []
        var current = pid
        for _ in 0..<32 {
            guard current > 1, !pids.contains(current) else { break }
            pids.append(current)
            guard let p = parent(current) else { break }
            current = p
        }
        if let r = responsible(pid), r > 1 { pids.append(r) }
        var out: [HostApp] = []
        for p in pids {
            guard let exe = executable(p), let path = outermostApp(exe), path != ownBundle,
                  let app = bundle(path), app.bundleID != "com.othermouse.app", !out.contains(app) else { continue }
            out.append(app)
        }
        return out
    }

    /// `/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper`
    /// → `/Applications/Visual Studio Code.app`.
    static func outermostApp(_ executable: String) -> String? {
        guard let r = executable.range(of: ".app/") else { return nil }
        return String(executable[..<r.lowerBound]) + ".app"
    }

    static let ownBundle = Bundle.main.bundlePath

    public static func hostApp(_ path: String) -> HostApp? {
        guard let bundle = Bundle(path: path), let id = bundle.bundleIdentifier else { return nil }
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? FileManager.default.displayName(atPath: path)
        return HostApp(bundleID: id, name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name)
    }

    public static func parentPID(_ pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(bitPattern: info.pbi_ppid)
    }

    public static func executablePath(_ pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// `responsibility_get_pid_responsible_for_pid` (libsystem SPI; looked up at run time, nil when absent).
    public static func responsiblePID(_ pid: Int32) -> Int32? {
        typealias Fn = @convention(c) (Int32) -> Int32
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return nil }
        let r = unsafeBitCast(sym, to: Fn.self)(pid)
        return r > 0 && r != pid ? r : nil
    }

    /// "Claude Code in Ghostty" / "Claude Code" / "An agent in Ghostty" / "An agent" for cards and menus.
    public static func label(agent: String?, host: HostApp?) -> String {
        let who = agent.map(prettyAgent) ?? "An agent"
        return host.map { "\(who) in \($0.name)" } ?? who
    }

    /// MCP `clientInfo.name` → a person-facing name for the clients we know; others as sent.
    public static func prettyAgent(_ name: String) -> String {
        let known: [(String, String)] = [("claude-code", "Claude Code"), ("claude-ai", "Claude"), ("codex", "Codex"),
                                         ("cursor", "Cursor"), ("opencode", "opencode"), ("windsurf", "Windsurf"),
                                         ("zed", "Zed"), ("visual-studio-code", "VS Code"), ("vscode", "VS Code"),
                                         ("gemini", "Gemini CLI"), ("goose", "Goose")]
        let n = name.lowercased()
        return known.first { n.hasPrefix($0.0) }?.1 ?? name
    }
}

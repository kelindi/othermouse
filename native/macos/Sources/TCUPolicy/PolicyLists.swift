import Foundation
import TCUProtocol

/// Forbidden targets and the AppPolicy decision.
public enum AppPolicy {
    public static let systemSecurity: Set<String> = [
        "com.apple.UserNotificationCenter", "com.apple.LocalAuthenticationRemoteService", "com.apple.SecurityAgent",
    ]
    public static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "org.alacritty", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty",
        "co.zeit.hyper", "com.github.wez.wezterm", "org.tabby", "com.mitchellh.ghostty", "com.raphaelamorim.rio",
        "dev.commandline.waveterm", "com.superlogical.rex", "dev.warp.Warp-Preview",
    ]
    public static let agentHosts: Set<String> = [
        "com.openai.codex", "com.openai.codex.alpha", "com.openai.codex.beta", "com.openai.codex.dev",
        "com.openai.codex.nightly", "com.openai.chat", "com.openai.chat.alpha", "com.openai.chat.beta",
        "com.openai.chat.nightly", "com.openai.chat.mac-debug", "com.othermouse.app",
        // The agent apps of TCUPolicy/Agents.swift: each can run shell commands or edit its own agent config.
        "com.anthropic.claudefordesktop", "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf",
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "dev.zed.Zed", "dev.zed.Zed-Preview",
        "ai.opencode.desktop", "com.block.goose",
    ]
    /// Password managers and screen mirroring: Computer History never records them. Agents may use them.
    public static let neverRecorded: Set<String> = [
        "com.apple.ScreenContinuity", "com.apple.keychainaccess", "com.apple.Passwords", "com.1password.1password",
        "com.1password.safari", "com.bitwarden.desktop", "com.dashlane.dashlanephonefinal", "com.lastpass.LastPass",
        "com.nordsec.nordpass", "me.proton.pass.electron", "me.proton.pass.catalyst",
    ]

    /// The forbidden-target override, kept in the service-owned approval store. `defaults write com.othermouse.app
    /// AllowForbiddenTargets -bool YES` only asks for it: the service turns it on after the user confirms on a card.
    public static var allowForbiddenTargets: Bool { ApprovalStore.shared.state.allowForbiddenTargets }

    public static func isForbidden(_ bundleID: String, allowForbidden: Bool = allowForbiddenTargets) -> Bool {
        if systemSecurity.contains(bundleID) { return true }
        return !allowForbidden && (terminals.contains(bundleID) || agentHosts.contains(bundleID))
    }

    /// `hosts`: the apps hosting the asking agent (`AgentHosts`); always forbidden, whatever the override says.
    public static func evaluate(_ target: AppTarget, config: TCUConfig = .load(),
                                allowForbidden: Bool = allowForbiddenTargets, hosts: [HostApp] = []) -> ComputerUseIPCAppPolicyResult {
        let host = hosts.first { $0.bundleID == target.bundleIdentifier }
        let decision: ComputerUseIPCAppPolicyDecision =
            host != nil || isForbidden(target.bundleIdentifier, allowForbidden: allowForbidden) ? .forbidden
            : (!config.computerUseEnabled || config.deniedApps.contains(target.bundleIdentifier)) ? .denied
            : .allowed
        return ComputerUseIPCAppPolicyResult(
            decision: decision,
            target: ComputerUseIPCTargetDescriptor(bundleIdentifier: target.bundleIdentifier, displayName: target.displayName,
                                                   appPath: target.appPath),
            reason: host.map { hostRefusal($0) })
    }

    /// Model-visible: the agent may not drive the app it runs in.
    public static func hostRefusal(_ host: HostApp) -> String {
        "Computer Use is not allowed to use '\(host.name)' because your agent is running in it."
    }
}

/// The parts of `~/.tcu/config.json` the driver reads.
public struct TCUConfig: Sendable {
    public var computerUseEnabled = true
    public var deniedApps: Set<String> = []
    /// `"<DeskText.configKey>": {"enabled": true}`: agents' launches go onto desks (TCUDesk). Off by default.
    public var desksEnabled = false

    public init() {}

    public static func load(from url: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".tcu/config.json")) -> TCUConfig {
        var config = TCUConfig()
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return config }
        if let cu = root["computerUse"] as? [String: Any] {
            config.computerUseEnabled = cu["enabled"] as? Bool ?? true
            config.deniedApps = Set(cu["deniedApps"] as? [String] ?? [])
        }
        if let desks = root[DeskText.configKey] as? [String: Any] { config.desksEnabled = desks["enabled"] as? Bool ?? false }
        return config
    }
}

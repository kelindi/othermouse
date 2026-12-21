import Foundation
import TCUProtocol

/// AX snapshot, render, diff, refetch, screenshots.
public enum TCUPerceptionModule {
    /// Only for a just-settled action on a revalidated target.
    public static func afterAction(_ ctx: RequestContext, observe: ComputerUseIPCAppPerformActionRequest.Observation) async throws -> ComputerUseIPCSnapshot {
        try await Perception.snapshot(ctx, full: false, afterAction: observe).snapshot
    }

    /// Registers this target's request handlers. Called once by TCUService at startup.
    public static func register(into router: RequestRouter) {
        router.register(ComputerUseIPCAppGetSnapshotRequest.self) { req, ctx in
            try await Perception.snapshot(ctx, full: req.disableDiff)
        }
        router.register(ComputerUseIPCAppStartRequest.self) { _, ctx in
            try await Perception.snapshot(ctx, full: true)
        }
        AgentActivityHub.shared.add(Perception.sessionWatcher)
    }
}

enum Perception {
    static let sessionWatcher = SessionWatcher()

    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    /// GetSnapshot / AppStart. The gate already resolved the app and started the session.
    static func snapshot(_ ctx: RequestContext, full: Bool, afterAction: ComputerUseIPCAppPerformActionRequest.Observation? = nil) async throws -> ComputerUseIPCSnapshotResult {
        guard let app = ctx.app else { throw ServiceError(.invalidApp, "No target app") }
        let obs = await AXSnapshotStore.shared.observe(app, full: full, afterAction: afterAction)
        var ref = app.ref
        ref.windowID = obs.windowID
        await AgentActivityHub.shared.post(.observed(ref))
        return ComputerUseIPCSnapshotResult(
            app: app.ipcApp,
            snapshot: ComputerUseIPCSnapshot(text: obs.text, screenshot: obs.screenshot.map { ComputerUseIPCScreenshot(url: $0, mimeType: "image/png") }),
            appSpecificInstructions: appInstructions(app))
    }

    /// `Resources/AppInstructions/<bundleId>.md`: inside Other Mouse.app, else the source tree (dev builds).
    /// Chromium-family browsers driven as native apps also get `browser.md` appended.
    static func appInstructions(_ app: ResolvedApp) -> String? {
        let isBrowser = app.bundleIdentifier != "com.spotify.client" && axEnablementAttribute(app) == "AXEnhancedUserInterface"
        let parts = [instructionFile(app.bundleIdentifier), isBrowser ? instructionFile("browser") : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    static func instructionFile(_ name: String) -> String? {
        let dirs = [Bundle.main.resourceURL?.appendingPathComponent("AppInstructions"),
                    URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Resources/AppInstructions")]
        for case let dir? in dirs {
            if let s = try? String(contentsOf: dir.appendingPathComponent(name + ".md"), encoding: .utf8) { return s }
        }
        return nil
    }

    /// `AXManualAccessibility` for Electron, `AXEnhancedUserInterface` for Chromium browsers and Spotify.
    static func axEnablementAttribute(_ app: ResolvedApp) -> String? {
        if app.bundleIdentifier == "com.spotify.client" { return "AXEnhancedUserInterface" }
        let frameworks = URL(fileURLWithPath: app.appPath).appendingPathComponent("Contents/Frameworks")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: frameworks.path)) ?? []
        if names.contains("Electron Framework.framework") { return "AXManualAccessibility" }
        if names.contains(where: { $0.hasSuffix(" Framework.framework") && ($0.contains("Chrom") || $0.contains("Edge") || $0.contains("Brave")) }) {
            return "AXEnhancedUserInterface"
        }
        return nil
    }
}

/// New session → new ID lineage; session end → revert AX enablement and drop state.
final class SessionWatcher: AgentActivityObserver, @unchecked Sendable {
    func handle(_ event: AgentActivityEvent) async {
        switch event {
        case .sessionStarted(let ref): await AXSnapshotStore.shared.sessionStarted(pid: ref.pid)
        case .sessionEnded(let ref): await AXSnapshotStore.shared.sessionEnded(pid: ref.pid)
        default: break
        }
    }
}

import AppKit
import Foundation

/// No interpreter evaluates user text: each value is escaped into a single
/// literal shell argument. A new terminal task never reuses an arbitrary chat.
struct SpatialLaunchPlan {
    let executable: URL
    let arguments: [String]
    let workspace: URL
    let script: URL
    static func quote(_ value:String) -> String { "'" + value.replacingOccurrences(of:"'",with:"'\\''") + "'" }
    var content:String {
        """
        #!/bin/bash
        set -eu
        /bin/rm -f -- \(Self.quote(script.path))
        cd -- \(Self.quote(workspace.path))
        exec \(([executable.path] + arguments).map(Self.quote).joined(separator:" "))
        """ + "\n"
    }
    static func arguments(for harness:Harness, prompt:String) -> [String]? {
        switch harness {
        case .claude: return ["--permission-mode","default","--",prompt]
        case .codex: return ["--sandbox","workspace-write","--ask-for-approval","on-request","--",prompt]
        default: return nil
        }
    }
}
@MainActor enum SpatialLaunch {
    /// Creates only a new isolated task workspace and private ephemeral launcher.
    /// Clicking a labeled destination is the user authorization for the prompt.
    static func open(_ draft:SpatialDraft, in harness:Harness, completion:@escaping @MainActor @Sendable (Bool)->Void) {
        open(prompt:draft.handoff,in:harness,completion:completion)
    }
    static func open(prompt:String, in harness:Harness, completion:@escaping @MainActor @Sendable (Bool)->Void) {
        guard !prompt.isEmpty, prompt.utf8.count <= 48_000,
              let cli = harness.spatialCLI(), let args = SpatialLaunchPlan.arguments(for:harness,prompt:prompt),
              let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier:"com.apple.Terminal") else { completion(false); return }
        let fm = FileManager.default
        let id = UUID().uuidString
        let root = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Other Mouse/Spatial Tasks",isDirectory:true)
        let work = root.appendingPathComponent(id,isDirectory:true)
        let tmp = fm.temporaryDirectory.appendingPathComponent("othermouse-handoff-"+id,isDirectory:true)
        let script = tmp.appendingPathComponent("Other Mouse " + harness.title + ".command")
        do {
            try fm.createDirectory(at:work,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try fm.createDirectory(at:tmp,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
            let plan = SpatialLaunchPlan(executable:cli,arguments:args,workspace:work,script:script)
            try plan.content.write(to:script,atomically:true,encoding:.utf8)
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:script.path)
        } catch { try? fm.removeItem(at:tmp); completion(false); return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([script],withApplicationAt:terminal,configuration:configuration) { app,error in
            let accepted = error == nil && app != nil
            Task { @MainActor in
                if !accepted { try? FileManager.default.removeItem(at:tmp); completion(false) }
                else {
                    // LaunchServices accepted the request, not evidence of inference.
                    completion(true)
                    Task { @MainActor in
                        try? await Task.sleep(for:.seconds(120))
                        try? FileManager.default.removeItem(at:tmp)
                    }
                }
            }
        }
    }
}

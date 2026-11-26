import AppKit
import TCUProtocol

/// Onboarding's "Test drive": a real run through this service's own router, in process: the gate starts a
/// session on Calculator (launching it hidden if needed), perception reads its tree, and actions click AC, 2, +, 2, =
/// with the overlay's cursor events, so the user sees the agent cursor, the live viewer and the menu-bar icon do what
/// they do for an agent. The turn is ended afterwards, which ends the session.
enum TestDrive {
    /// The service's router, kept by `TCUPolicyModule.register`.
    nonisolated(unsafe) static var router: RequestRouter?
    static let app = "com.apple.calculator"
    static let thread = "othermouse-test-drive"
    /// Calculator's buttons as its AX tree names them (title, description or identifier), in click order.
    static let keys: [[String]] = [["All Clear", "AllClear", "Clear", "AC"], ["2", "Two"], ["Add", "+", "Plus"],
                                   ["2", "Two"], ["Equals", "=", "Equal"]]

    /// Opens Calculator in front, beside `frame` (the onboarding window), so the user watches the run in the app itself
    /// rather than only in the viewer. The run still goes through background delivery, as an agent's would.
    @MainActor static func bringForward(beside frame: NSRect?) async {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) else { return }
        ExpectedActivations.shared.expect(bundleID: app, for: 5)  // in front on purpose (may be a cold launch)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        guard let running = try? await NSWorkspace.shared.openApplication(at: url, configuration: config) else { return }
        let ax = AXUIElementCreateApplication(running.processIdentifier)
        var window: AXUIElement?
        for _ in 0..<20 {  // a cold launch takes a moment to show its window
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &v) == .success,
               let w = (v as? [AXUIElement])?.first { window = w; break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let window, let frame, let top = NSScreen.screens.first?.frame.maxY,
              let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) else { return }
        var size = CGSize(width: 230, height: 410)
        var sv: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sv) == .success, let sv {
            AXValueGetValue(sv as! AXValue, .cgSize, &size)  // swiftlint:disable:this force_cast
        }
        let vf = screen.visibleFrame
        var x = frame.maxX + 16
        if x + size.width > vf.maxX { x = frame.minX - 16 - size.width }
        guard x >= vf.minX else { return }  // no space either side: leave it where it opened
        var origin = CGPoint(x: x, y: top - frame.maxY)  // AX is top-left, y down from the primary screen's top
        if let v = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, v) }
        try? await Task.sleep(for: .milliseconds(250))
    }

    static func run() async throws {
        guard let router else { throw ServiceError(.unknownError, "The service is not running.") }
        let turn = UUID().uuidString
        let ctx = RequestContext(senderPID: getpid(), turn: TurnMetadata(threadID: thread, turnID: turn))
        func send<R: TCURequest>(_ r: R) async throws -> R.Response {
            let data = try await router.handle(typeName: R.typeName, request: JSONEncoder().encode(r), context: ctx)
            return try JSONDecoder().decode(R.Response.self, from: data)
        }
        func act(_ a: ComputerUseIPCAction) async throws {
            _ = try await send(ComputerUseIPCAppPerformActionRequest(app: app, action: a))
            try await Task.sleep(for: .milliseconds(350))
        }
        do {
            let tree = try await send(ComputerUseIPCAppStartRequest(app: app)).snapshot.text
            let ids = keys.map { button(in: tree, named: $0) }
            if ids.dropFirst().allSatisfy({ $0 != nil }) {
                for case let id? in ids {
                    try await act(.click(at: .elementID(id), mouseButton: 0, clickCount: 1, duration: nil, key: nil))
                }
            } else {
                try await act(.type("2+2="))  // an unfamiliar Calculator tree; typing still shows the run
            }
            _ = try await send(ComputerUseIPCAppGetSnapshotRequest(app: app, disableDiff: false))
            try await Task.sleep(for: .milliseconds(900))  // let the user see the result with the cursor resting
        } catch {
            await PolicyEngine.shared.turnEnded(threadID: thread, turnID: turn)
            throw error
        }
        await PolicyEngine.shared.turnEnded(threadID: thread, turnID: turn)
    }

    /// The id of the first `button` line in a rendered tree whose title or a label (with or without its
    /// `Description:` / `ID:` prefix) is one of `names`, ignoring case.
    static func button(in tree: String, named names: [String]) -> String? {
        let wanted = Set(names.map { $0.lowercased() })
        for raw in tree.split(separator: "\n") {
            let line = raw.drop { $0 == "\t" }
            guard let space = line.firstIndex(of: " "), Int(line[..<space]) != nil else { continue }
            var rest = line[line.index(after: space)...]
            guard rest.hasPrefix("button") else { continue }
            rest = rest.dropFirst("button".count).drop { $0 == " " }
            if rest.hasPrefix("("), let close = rest.firstIndex(of: ")") { rest = rest[rest.index(after: close)...].drop { $0 == " " } }
            let items = rest.components(separatedBy: ", ").map { item -> String in
                guard let colon = item.range(of: ": ") else { return item }
                return String(item[colon.upperBound...])
            }
            if items.contains(where: { wanted.contains($0.lowercased()) }) { return String(line[..<space]) }
        }
        return nil
    }
}

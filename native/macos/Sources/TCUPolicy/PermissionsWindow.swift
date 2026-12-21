import AppKit
import TCUProtocol
import SwiftUI
import TCUOverlay

/// "Enable Other Mouse" window: a small paper window with the mark, one line of
/// explanation, one row per permission (status and an `Open` link to its System Settings pane), then the optional
/// Agents section (one row per agent: its logo, name and status, and Add or Copy prompt; Add to all). Polls every
/// second; once both permissions are granted it says "Ready." and closes itself a moment later, unless a one-click
/// agent is installed without Other Mouse or it was opened for the agents (Settings' "Add to agents…").
@MainActor
public final class PermissionsWindowController: NSObject, NSWindowDelegate {
    public static let shared = PermissionsWindowController()

    private var window: NSWindow?
    private var timer: Timer?
    private let model = PermissionsModel()
    private var closing = false
    /// Opened for the agents: never closes by itself.
    private var keepOpen = false
    /// UI demo only: fixed statuses instead of TCC.
    var statusOverride: TCUPermissionsStatus?
    var agentsModel: PermissionsModel { model }

    public var isOpen: Bool { window?.isVisible == true }

    nonisolated public static func status() -> TCUPermissionsStatus {
        TCUPermissionsStatus(accessibility: AXIsProcessTrusted(), screenRecording: screenRecording())
    }

    /// CGPreflightScreenCaptureAccess is cached until the process relaunches, so a grant made while we run reads as off.
    /// Another app's window title is only visible with Screen Recording, and that check is live (ScreenCaptureKit, which
    /// does the capturing, also checks live).
    nonisolated static func screenRecording() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        let me = getpid()
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains {
            ($0[kCGWindowLayer as String] as? Int) == 0 && ($0[kCGWindowOwnerPID as String] as? Int32) != me
                && ($0[kCGWindowName as String] as? String)?.isEmpty == false
        }
    }

    public func show(agents: Bool = false) {
        // Onboarding is up: it has the same rows; take the user there instead of opening a second window.
        if OnboardingWindowController.shared.isOpen {
            OnboardingWindowController.shared.show(step: agents ? .agents : .permissions, activate: false)
            return
        }
        if window == nil { build() }
        closing = false
        keepOpen = keepOpen || agents
        refresh()
        window?.center()
        window?.orderFrontRegardless()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { PermissionsWindowController.shared.refresh() }
        }
    }

    var currentWindow: NSWindow? { window }

    func build() {
        model.openAccessibility = { [weak self] in self?.openAccessibility() }
        model.openScreenRecording = { [weak self] in self?.openScreenRecording() }
        let host = NSHostingView(rootView: PermissionsView(model: model))
        model.onResize = { [weak self, weak host] in
            guard let window = self?.window, let host, window.contentView?.frame.size != host.fittingSize else { return }
            let top = window.frame.maxY
            window.setContentSize(host.fittingSize)
            window.setFrameTopLeftPoint(CGPoint(x: window.frame.minX, y: top))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: PermissionsView.width, height: 220),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "Enable \(PolicyStyle.productName)"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = Brand.paperColor
        window.contentView = host
        window.setContentSize(host.fittingSize)
        window.isReleasedWhenClosed = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.delegate = self
        self.window = window
    }

    func refresh() {
        let s = statusOverride ?? Self.status()
        model.accessibility = s.accessibility
        model.screenRecording = s.screenRecording
        model.refreshAgents()
        guard s.accessibility && s.screenRecording, !model.agentsPending, !keepOpen, !closing, window?.isVisible == true
        else { return }
        closing = true  // "Ready." for a beat, then close
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            MainActor.assumeIsolated { if self?.closing == true { self?.window?.close() } }
        }
    }

    private func openAccessibility() { Permission.accessibility.open() }
    private func openScreenRecording() { Permission.screenRecording.open() }

    public func windowWillClose(_ notification: Notification) {
        timer?.invalidate()
        timer = nil
        keepOpen = false
    }
}

@MainActor
final class PermissionsModel: ObservableObject {
    @Published var accessibility = false
    @Published var screenRecording = false
    var openAccessibility: () -> Void = {}
    var openScreenRecording: () -> Void = {}
    var ready: Bool { accessibility && screenRecording }

    @Published var agents: [Harness: AgentStatus] = [:]
    /// How to run `tcu install` (nil: one-click rows offer the Terminal command, prompts use placeholder paths).
    @Published var cli: Harness.CLI?
    /// The last failed add, one line.
    @Published var agentError: String?
    var onResize: () -> Void = {}
    /// Why Add is off: the app runs from outside Applications (configs would point at a temporary copy).
    var blocked: String? = AppLocation.installBlocked
    /// UI demo: a fake home, and no system-wide lookups.
    var home = FileManager.default.homeDirectoryForCurrentUser
    var systemDirs = Harness.systemDirs
    var apps: Harness.AppLookup = Harness.launchServices
    /// App icons, looked up once (always from this Mac, also in the demo).
    let logos: [Harness: NSImage] = Dictionary(uniqueKeysWithValues: Harness.allCases.compactMap { h in h.logo().map { (h, $0) } })
    /// A one-click agent that is installed without Other Mouse.
    var agentsPending: Bool { Harness.oneClick.contains { agents[$0] == .available || agents[$0] == .adding } }

    func refreshAgents() {
        let c = Harness.CLI.load(home: home)
        if c != cli { cli = c }
        for h in Harness.allCases where agents[h] != .adding {
            let s: AgentStatus = h.added(home: home) ? .added
                : h.installed(home: home, system: systemDirs, apps: apps) ? .available : .notInstalled
            if agents[h] != s { agents[h] = s }
        }
    }

    /// Adds Other Mouse to the one-click `harnesses` that are installed, one after another (the installer also edits
    /// shared files).
    func add(_ harnesses: [Harness]) {
        guard let cli, blocked == nil else { return }
        let todo = harnesses.filter { $0.isOneClick && agents[$0] == .available }
        guard !todo.isEmpty else { return }
        agentError = nil
        for h in todo { agents[h] = .adding }
        Task {
            for h in todo {
                if let e = await h.add(with: cli, home: home) { agentError = "\(h.title): \(e)" }
                agents[h] = h.added(home: home) ? .added : .available
            }
        }
    }
}

struct PermissionsView: View {
    static let width: CGFloat = 372
    @ObservedObject var model: PermissionsModel

    var body: some View {
        VStack(spacing: 0) {
            PolicyStyle.mark(model.ready ? .observing : .waiting, side: 30)  // amber: waiting on you; lime: live
                .accessibilityHidden(true)
            Group {
                if model.ready {
                    PolicyStyle.Display("Ready.", size: 30)
                        .padding(.top, 10)
                } else {
                    Text("\(PolicyStyle.productName) needs two permissions to see and use the apps you ask it to.")
                        .font(PolicyStyle.text(12.5))
                        .foregroundStyle(PolicyStyle.soft)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 14)
                }
            }
            .frame(height: 52)
            VStack(spacing: 0) {
                PermissionLine(permission: .accessibility, granted: model.accessibility, open: model.openAccessibility)
                PermissionLine(permission: .screenRecording, granted: model.screenRecording, open: model.openScreenRecording)
            }
            .overlay(alignment: .bottom) { Hairline() }
            .padding(.top, 14)
            AgentsSection(model: model)
                .padding(.top, 22)
        }
        .padding(.top, 34)  // under the transparent title bar
        .padding(.horizontal, 24)
        .padding(.bottom, 22)
        .frame(width: Self.width)
        .background(PolicyStyle.paper)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in
            DispatchQueue.main.async { model.onResize() }  // not from inside the layout pass
        }
    }
}

/// One permission: status dot, name, mono state, and `Open` while it is off.
struct PermissionLine: View {
    let permission: Permission
    let granted: Bool
    let open: () -> Void

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: permission == .accessibility ? "accessibility" : "rectangle.dashed.badge.record")
                .font(.system(size: 14)).foregroundStyle(PolicyStyle.soft)
                .frame(width: 22).accessibilityHidden(true)
            Text(permission.title).font(PolicyStyle.text(13)).foregroundStyle(PolicyStyle.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("\(permission.title), \(granted ? "allowed" : "not allowed")")
            Spacer(minLength: 8)
            if granted {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(PolicyStyle.granted)
                    .frame(height: 22).accessibilityHidden(true)
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
            } else {
                Button("Open", action: open)
                    .fixedSize()
                    .buttonStyle(.bordered).controlSize(.small)
                    .accessibilityLabel("Open \(permission.title) in System Settings")
            }
        }
        .frame(minHeight: 44)
        .overlay(alignment: .top) { Hairline() }
        .animation(.easeOut(duration: 0.2), value: granted)
    }
}

/// "Agents": one row per agent in `Harness.rows` order, and "Add to all" while a one-click agent still lacks
/// Other Mouse.
struct AgentsSection: View {
    @ObservedObject var model: PermissionsModel

    var body: some View {
        let rows = Harness.rows(model.agents)
        let pending = Harness.oneClick.contains { model.agents[$0] == .available }
        VStack(spacing: 0) {
            HStack {
                Spacer()
                if pending && model.cli != nil && model.blocked == nil {
                    Button("Add all") { model.add(Harness.oneClick) }
                        .buttonStyle(.plain)
                        .font(PolicyStyle.text(11.5, .medium))
                        .foregroundStyle(PolicyStyle.ink)
                }
            }
            .frame(height: 24)
            VStack(spacing: 0) {
                ForEach(rows) { AgentRow(model: model, harness: $0) }
            }
            .overlay(alignment: .bottom) { Hairline() }
            .animation(.easeOut(duration: 0.2), value: rows)
            if let error = model.agentError {
                note(error).lineLimit(1).truncationMode(.tail)
            } else if let blocked = model.blocked {
                note(blocked)
            } else if model.cli == nil {
                note("Run othermouse once in a terminal to fill in the paths.")
            }
        }
    }

    private func note(_ s: String) -> some View {
        Text(s)
            .font(PolicyStyle.text(11)).foregroundStyle(PolicyStyle.muted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
    }
}

/// One agent: logo, name, a grey status line, and one control: Add → spinner → ✓ Added for the one-click agents
/// (Copy command without cli.json), Show and Copy prompt for the rest. The prompt unfolds under the row.
struct AgentRow: View {
    @ObservedObject var model: PermissionsModel
    let harness: Harness
    @State private var copied = false

    private var state: AgentStatus { model.agents[harness] ?? .notInstalled }
    private var command: String {
        // The bundled CLI (cli.json without node) by its full path; `tcu` in a dev checkout.
        let exe = model.cli.flatMap { $0.node == nil ? "\"\($0.cli)\"" : nil } ?? "tcu"
        return "\(exe) install \(harness.rawValue) --write ~"
    }
    private var usesPrompt: Bool { !harness.isOneClick && state != .added }

    var body: some View {
        HStack(spacing: 11) {
            AgentLogo(harness: harness, image: model.logos[harness])
            Text(harness.title).font(PolicyStyle.text(13)).foregroundStyle(PolicyStyle.ink)
            Spacer(minLength: 8)
            control
        }
        .frame(height: 44)
        .opacity(state == .notInstalled ? 0.45 : 1)
        .overlay(alignment: .top) { Hairline() }
    }

    @ViewBuilder private var control: some View {
        switch state {
        case .notInstalled:
            EmptyView()
        case .adding:
            ProgressView().controlSize(.small).frame(width: 40)
        case .added:
            HStack(spacing: 4) {
                Image(systemName: "checkmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(PolicyStyle.granted)
                Text("Added")
            }
            .font(PolicyStyle.text(11.5)).foregroundStyle(PolicyStyle.muted)
            .accessibilityElement(children: .combine)
        case .available where usesPrompt:
            copyButton("Copy prompt", harness.setupPrompt(model.cli))
                .accessibilityLabel("Copy the setup prompt for \(harness.title)")
        case .available:
            if model.cli != nil {
                Button("Add") { model.add([harness]) }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(model.blocked != nil)
                    .accessibilityLabel("Add \(PolicyStyle.productName) to \(harness.title)")
            } else {
                copyButton("Copy command", command)
                    .accessibilityLabel("Copy the Terminal command for \(harness.title)")
            }
        }
    }

    /// A small bordered button that copies `text` and says "Copied" for 1.5 s (its width never changes).
    private func copyButton(_ title: String, _ text: String) -> some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        } label: {
            ZStack {
                Text(title).hidden()
                Text(copied ? "Copied" : title)
            }
        }
        .buttonStyle(.bordered).controlSize(.small)
    }
}

/// The app's own icon at 28 pt, or a quiet monogram tile the size of an icon's artwork.
struct AgentLogo: View {
    let harness: Harness
    let image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high)
            } else {
                let tile = RoundedRectangle(cornerRadius: 7, style: .continuous)
                let other = harness == .other  // "Another agent": an open, dashed tile with a plus
                tile.fill(other ? Color.clear : PolicyStyle.well)
                    .overlay { tile.strokeBorder(PolicyStyle.rule, style: StrokeStyle(lineWidth: 1, dash: other ? [2.5, 2] : [])) }
                    .overlay {
                        if other {
                            Image(systemName: "plus").font(.system(size: 10, weight: .medium)).foregroundStyle(PolicyStyle.soft)
                        } else {
                            Text(harness.monogram).font(PolicyStyle.text(10.5, .semibold)).foregroundStyle(PolicyStyle.soft)
                        }
                    }
                    .padding(2.5)  // app icons leave this margin around their artwork
            }
        }
        .frame(width: 28, height: 28)
        .accessibilityHidden(true)
    }
}


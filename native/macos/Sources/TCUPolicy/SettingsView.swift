import AppKit
import SwiftUI
import TCUOverlay
import TCUProtocol

private typealias S = PolicyStyle.Settings
private typealias P = PolicyStyle

/// The Settings window: a small stage (a mock screen) that illustrates whichever row
/// is hovered, focused or changed, a one-line caption, the state key, the rows and a one-line
/// footer. Every change is written to `~/.tcu/config.json` at once.
struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @State private var previewState = AgentState.acting
    @State private var paused = PauseState.isPaused
    @FocusState private var focus: Topic?

    var body: some View {
        let o = model.overlay, pinned = model.pinned, topic = model.topic
        let two = o.cursor.enabled && o.cursor.style == .two, fixed = TrailChoice(o) == .fixed
        VStack(alignment: .leading, spacing: 0) {
            // The title is the native window title (Settings.swift); a custom title view here got clipped on macOS 26.
            Color.clear.frame(height: S.titleBarHeight)  // clears the transparent title bar
            if let error = model.error {
                Text(error).font(P.text(11)).foregroundStyle(P.red).padding(.top, 4)
            }
            // Pause / Resume sits here too, not only in the status menu: a crowded menu bar can hide the status item.
            ZStack(alignment: .trailing) {
                Picker("Page", selection: $model.page) {
                    ForEach(SettingsPage.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .frame(maxWidth: .infinity)
                Button { if model.localPreview { paused.toggle() } else { Pause.toggle() } } label: {
                    Label(paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill")
                }
                .controlSize(.small)
                .help("\(paused ? "Resume" : "Pause") \(P.productName) (\(Pause.hotKeyLabel))")
            }
            .padding(.bottom, 14)
            if model.localPreview {
                Text("Local preview · cursor changes stay here. Live agent setup is read-only.")
                    .font(P.text(11)).foregroundStyle(P.soft).padding(.bottom, 10)
            }
            if paused { if model.localPreview { Text("Preview paused").font(P.text(12)).foregroundStyle(P.soft).padding(.bottom,14) } else { PausedBanner().padding(.bottom,14) } }
            VStack(spacing: 0) {
                switch model.page {
                case .cursor: cursorPage(o, pinned: pinned, topic: topic, two: two, fixed: fixed)
                case .agents: SettingsAgentsPage(model: model).disabled(model.localPreview)
                }
            }
            if model.localPreview {
                HStack {
                    Text("Installed settings unchanged").font(P.text(11)).foregroundStyle(P.soft)
                    Spacer()
                    Button("Reset preview") { model.resetToDefaults() }.buttonStyle(.borderless)
                }.padding(.top,14)
            } else { Footer(model:model).padding(.top,14) }
        }
        .padding(.horizontal, S.padding)
        .padding(.bottom, 16)
        .frame(width: S.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.onHeight?($0) }
        .frame(maxHeight: .infinity, alignment: .top)  // pinned to the top while the window resizes
        .background(P.paper)
        .font(P.text(13))
        .foregroundStyle(P.ink)
        .onChange(of: focus) { if let focus { model.topic = focus } }
        .onReceive(NotificationCenter.default.publisher(for: Pause.didChange)) { _ in paused = PauseState.isPaused }
        .onAppear { paused = PauseState.isPaused }
        .onChange(of: model.page) { if model.page == .agents && !model.localPreview { model.reload() } }
    }

    @ViewBuilder private func cursorPage(_ o: OverlayConfig, pinned: AgentState?, topic: Topic, two: Bool, fixed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Stage(config: o, state: $previewState, pinned: pinned, topic: topic, still: model.stillStage, desks: model.desks)
            Text(Self.caption(topic, o, pinned: pinned, desks: model.desks))
                .font(P.text(11.5)).foregroundStyle(P.soft).lineLimit(1)
                .accessibilityAddTraits(.updatesFrequently)
            StateKey(current: previewState, pinned: pinned, config: o) { s in
                model.pinned = pinned == s ? nil : s
                model.topic = .key
            }
            .dimmed(!two)
        }
        .padding(.top, 4)
        VStack(spacing: 0) {
            ChoiceRow(title: "Cursor", selection: Binding(get: { CursorChoice(o) }, set: { $0.apply(to: &model.overlay) }),
                      options: CursorChoice.allCases, label: \.title)
                .illustrates(.cursor, $model.topic, $focus)
            // Rows never come and go (the window would jump): what the cursor setting turns off is dimmed, and
            // the fixed trailing color's swatches fade in beside its control.
            ChoiceRow(title: "Trailing pointer", selection: Binding(get: { TrailChoice(o) }, set: { $0.apply(to: &model.overlay) }),
                      options: TrailChoice.allCases, label: \.title) {
                Swatches(title: "Trailing color", color: $model.overlay.cursor.trailColor)
                    .opacity(fixed ? 1 : 0)
                    .disabled(!fixed)
                    .accessibilityHidden(!fixed)
                    .animation(model.motion, value: fixed)
            }
            .dimmed(!two)
            .illustrates(.trail, $model.topic, $focus)
            ColorRow(title: "Agent color", color: Binding(get: { o.agentColor }, set: { model.overlay.cursor.color = $0 }))
                .dimmed(!o.cursor.enabled)
                .illustrates(.color, $model.topic, $focus)
            ChoiceRow(title: "Presence", selection: $model.overlay.presence,
                      options: OverlayConfig.Presence.allCases, label: \.title)
                .illustrates(.presence, $model.topic, $focus)
            ChoiceRow(title: "Live viewer", selection: $model.overlay.viewer.mode,
                      options: OverlayConfig.ViewerMode.allCases, label: \.title)
                .illustrates(.viewer, $model.topic, $focus)
            ChoiceRow(title: DeskText.settingTitle,
                      selection: Binding(get: { model.desks ? DeskChoice.on : .off }, set: { model.desks = $0 == .on }),
                      options: DeskChoice.allCases, label: \.title)
                .dimmed(!model.desksAvailable)
                .illustrates(.desks, $model.topic, $focus)
        }
        .overlay(alignment: .bottom) { Hairline() }
        .padding(.top, S.sectionGap - 4)
    }

    /// The line under the stage: what the illustrated setting does.
    static func caption(_ topic: Topic, _ c: OverlayConfig, pinned: AgentState?, desks: Bool = false) -> String {
        switch topic {
        case .desks: return desks ? DeskText.settingOn : DeskText.settingOff
        case .cursor:
            switch CursorChoice(c) {
            case .two: return "Two pointers: the agent's, and one behind it that shows what it is doing."
            case .classic: return "A single graphite arrow with a soft halo."
            case .off: return "No cursor. The menu-bar icon still shows when the agent works."
            }
        case .color: return "The agent's pointer, and its color in the menu bar."
        case .trail:
            return TrailChoice(c) == .fixed ? "The trailing pointer keeps one color." : "The trailing pointer's color shows what the agent is doing."
        case .key:
            return pinned.map { "Showing \(StateKey.label($0)). Click it again to cycle." } ?? "Cycling through the states."
        case .presence:
            switch c.presence {
            case .menubar: return "Only the menu-bar icon changes while the agent works."
            case .banner: return "A slim banner under the menu bar while the agent works."
            }
        case .viewer:
            switch c.viewer.mode {
            case .auto: return "When the agent's window is covered, a small live view shows it."
            case .always: return "A small live view of the agent's window stays in the corner."
            case .never: return "No live view, even when the agent's window is covered."
            }
        }
    }
}

/// What the stage illustrates.
enum Topic: Hashable { case cursor, color, trail, key, presence, viewer, desks }

extension View {
    /// A row that does not apply right now: faded and disabled, kept in place.
    func dimmed(_ off: Bool) -> some View {
        opacity(off ? 0.35 : 1).disabled(off)
    }

    /// Hovering, focusing or changing this row makes the stage illustrate `topic`.
    func illustrates(_ topic: Topic, _ current: Binding<Topic>, _ focus: FocusState<Topic?>.Binding) -> some View {
        onHover { if $0 { current.wrappedValue = topic } }
            .focused(focus, equals: topic)
    }
}

/// The Trailing pointer row: the state colors, or one fixed color (`cursor.trail: "fixed"`). `ink` reads as fixed;
/// `session` (config only) as state.
enum TrailChoice: String, CaseIterable, Identifiable {
    case state, fixed
    var id: Self { self }
    var title: String { switch self { case .state: "Shows state"; case .fixed: "Fixed" } }
    init(_ c: OverlayConfig) { self = c.cursor.trail == .fixed || c.cursor.trail == .ink ? .fixed : .state }
    func apply(to c: inout OverlayConfig) { c.cursor.trail = self == .fixed ? .fixed : .state }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(P.rule).frame(height: 1).accessibilityHidden(true) }
}

// MARK: - Preview

/// A tiny screen: grey desk, menu bar with the status item, an app window whose buttons the real overlay cursor
/// glides between. It illustrates `topic`: the status item lights up or the banner slides in (presence); another
/// window covers the app and the glance chip appears (live viewer). The banner and status glyph are the real overlay
/// drawings, scaled down.
struct Stage: View {
    let config: OverlayConfig
    @Binding var state: AgentState
    let pinned: AgentState?
    let topic: Topic
    var still = false
    /// Desks are on: illustrating them, the agent's window leaves the screen and only the live view stays.
    var desks = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false
    static let targets = ["Save", "Format", "Done", "Bold"]  // in `CursorPreviewView.stops` order
    /// Scale of the menu-bar chrome (the banner) against the real thing.
    static let k: CGFloat = 0.6
    static let bar: CGFloat = 32 * k

    var body: some View {
        let dark = scheme == .dark
        let presence = topic == .presence ? config.presence : nil
        let viewer = topic == .viewer ? config.viewer.mode : nil
        let covered = viewer == .auto || viewer == .never
        let onDesk = topic == .desks && desks
        let chip = viewer == .auto || viewer == .always || onDesk
        let banner = StageArt.shared.banner(state: state, config: config, dark: dark)
        let motion: Animation? = reduceMotion || still ? nil : .easeOut(duration: 0.2)
        GeometryReader { geo in
            let size = geo.size
            ZStack(alignment: .topLeading) {
                AppWindow(title: "TextEdit", frame: Self.windowFrame(size))
                    .opacity(onDesk ? 0 : 1)
                ForEach(Array(zip(CursorPreviewView.stops, Self.targets).enumerated()), id: \.offset) { _, t in
                    // The cursor's tip lands a little right of the chip's middle, like a real click on a button.
                    Text(t.1)
                        .font(P.text(10.5))
                        .foregroundStyle(P.soft)
                        .padding(.horizontal, 9)
                        .frame(height: 20)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(P.paper))
                        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(P.rule, lineWidth: 0.5))
                        .position(x: size.width * t.0.x - 2, y: size.height * t.0.y)
                        .opacity(onDesk ? 0 : 1)
                }
                CursorPreview(config: config, state: $state, pinned: pinned)
                    .opacity(covered || onDesk ? 0 : 1)  // the window over it hides the overlay cursor too
                // Fade the cover in place so rapid row changes never sweep across the stage.
                AppWindow(title: "Notes", frame: Self.windowFrame(size).offsetBy(dx: -18, dy: 14))
                    .opacity(covered ? 1 : 0)
                if chip { GlanceChip(size: size).transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing))) }
                if presence == .banner, let b = banner {
                    Image(nsImage: b).resizable()
                        .frame(width: b.size.width * Self.k, height: b.size.height * Self.k)
                        .position(x: size.width / 2, y: Self.bar + 6 + b.size.height * Self.k / 2)
                        .transition(.opacity.combined(with: .offset(y: -6)))
                }
                MenuBarStrip(width: size.width, status: topic == .presence ? state : nil, config: config, pulse: pulse)
            }
            .animation(motion, value: topic)
            .animation(motion, value: config.presence)
            .animation(motion, value: config.viewer.mode)
            .animation(motion, value: desks)
        }
        .background(P.well)
        .clipShape(RoundedRectangle(cornerRadius: S.stageRadius, style: .continuous))
        .frame(height: S.stageHeight)
        .onChange(of: presencePulseKey) { pulseOnce() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Preview")
        .accessibilityValue(StateKey.label(state))
    }

    /// Pulse the status item each time "Menu bar" is illustrated.
    private var presencePulseKey: Bool { topic == .presence && config.presence == .menubar }
    private func pulseOnce() {
        guard presencePulseKey, !reduceMotion else { return }
        withAnimation(.easeOut(duration: 0.1)) { pulse = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { withAnimation(.easeOut(duration: 0.1)) { pulse = false } }
    }

    static func windowFrame(_ size: CGSize) -> CGRect {
        CGRect(x: size.width * 0.1, y: bar + 12, width: size.width * 0.8, height: size.height - bar - 22)
    }
}

/// The real banner, rendered offscreen once per state / colors / appearance.
@MainActor final class StageArt {
    static let shared = StageArt()
    private var cache: [String: NSImage?] = [:]

    func banner(state: AgentState, config: OverlayConfig, dark: Bool) -> NSImage? {
        var c = config
        c.banner.appearance = dark ? .dark : .light
        let key = "\(state)\(c.agentColor)\(c.cursor.trail)\(c.cursor.trailColor)\(c.cursor.trailStates)\(dark)\(c.usingComputer)"
        if let hit = cache[key] { return hit }
        let view = AgentOverlay.demoBanner(state: state, config: c)
        let art = view.layerPNG(scale: 2).flatMap(NSImage.init(data:)).map { $0.size = view.bounds.size; return $0 }
        cache[key] = art
        return art
    }
}

/// The menu bar across the stage's top: menus on the left, the status item and clock on the right.
struct MenuBarStrip: View {
    let width: CGFloat
    /// The status item's state while presence is illustrated (lit in the state colors), else idle.
    let status: AgentState?
    let config: OverlayConfig
    let pulse: Bool

    var body: some View {
        let h = Stage.bar
        ZStack(alignment: .top) {
            Rectangle().fill(P.paper.opacity(0.92)).frame(height: h)
            HStack(spacing: 9) {
                Image(systemName: "applelogo").font(.system(size: 8.5))
                Text("TextEdit").fontWeight(.semibold)
                Text("File"); Text("Edit")
                Spacer()
                let glyph = PolicyStyle.statusImage(status, config: config)
                Image(nsImage: glyph).renderingMode(glyph.isTemplate ? .template : .original)
                    .resizable().frame(width: 12, height: 12)
                    .scaleEffect(pulse ? 1.35 : 1)
                Text("9:41")
            }
            .font(P.text(8.5))
            .foregroundStyle(P.ink)
            .padding(.horizontal, 10)
            .frame(height: h)
        }
        .frame(width: width)
    }
}

/// A small window: paper, hairline, traffic lights and a title.
struct AppWindow: View {
    let title: String
    let frame: CGRect

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { _ in Circle().fill(P.rule).frame(width: 6, height: 6) }
                Spacer()
            }
            .overlay { Text(title).font(P.text(9, .medium)).foregroundStyle(P.muted) }
            .padding(.horizontal, 8)
            .frame(height: 18)
            Spacer()
        }
        .frame(width: frame.width, height: frame.height)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(P.paper)
            .shadow(color: .black.opacity(0.08), radius: 3, y: 1))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(P.rule, lineWidth: 0.5))
        .offset(x: frame.minX, y: frame.minY)
    }
}

/// The live viewer's glance chip in the stage's corner: the agent's window in miniature, `textedit · live`.
struct GlanceChip: View {
    let size: CGSize

    var body: some View {
        let w: CGFloat = 78, h: CGFloat = 52
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(P.paper)
                .overlay(alignment: .top) {
                    HStack(spacing: 2) { ForEach(0..<3, id: \.self) { _ in Circle().fill(P.rule).frame(width: 3, height: 3) } ; Spacer() }
                        .padding(4)
                }
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.black.opacity(0.18), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
            Text("textedit · live").font(P.mono(6.5)).foregroundStyle(Color(nsColor: Brand.lightFG.nsColor))
                .padding(.horizontal, 4).padding(.vertical, 1.5)
                .background(RoundedRectangle(cornerRadius: 3).fill(Color(nsColor: Brand.ink.nsColor)))
                .padding(4)
        }
        .frame(width: w, height: h)
        .offset(x: size.width - w - 10, y: size.height - h - 10)
    }
}

/// `CursorPreviewView` (TCUOverlay) in SwiftUI; reports its state for the key and takes a pinned one.
struct CursorPreview: NSViewRepresentable {
    let config: OverlayConfig
    @Binding var state: AgentState
    let pinned: AgentState?

    func makeNSView(context: Context) -> CursorPreviewView {
        let v = CursorPreviewView(demo: true)
        v.showsCaption = false
        return v
    }
    func updateNSView(_ view: CursorPreviewView, context: Context) {
        view.config = config
        let binding = $state
        view.onState = { s in DispatchQueue.main.async { binding.wrappedValue = s } }
        view.pinned = pinned
    }
}

/// One line under the preview: what each trailing-pointer color means (as `config` paints it), the current one in
/// ink. Each is a button that pins that state in the preview.
struct StateKey: View {
    let current: AgentState
    let pinned: AgentState?
    let config: OverlayConfig
    let pin: (AgentState) -> Void

    static func label(_ s: AgentState) -> String {
        switch s {
        case .acting: "acting"
        case .observing: "reading"
        case .waiting: "waiting for you"
        case .error: "error"
        case .paused: "stopped"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            ForEach(AgentState.allCases.filter { $0 != .waiting }, id: \.self) { s in
                Button { pin(s) } label: {
                    HStack(spacing: 5) {
                        dot(s).frame(width: 7, height: 7)
                        Text(Self.label(s)).foregroundStyle(s == current ? P.ink : P.soft)
                            .underline(pinned == s, color: P.soft)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Self.label(s))
                .accessibilityHint(pinned == s ? "Pinned. Activate to let the preview cycle." : "Show this state in the preview")
                .accessibilityAddTraits(pinned == s ? .isSelected : [])
            }
        }
        .font(P.text(11))
    }

    @ViewBuilder private func dot(_ s: AgentState) -> some View {
        switch config.trailPaint(s, session: "preview") {
        case .hollow: Circle().strokeBorder(P.soft, lineWidth: 1.2)
        case .solid(let c): Circle().fill(Color(nsColor: c.nsColor)).overlay(Circle().strokeBorder(P.soft.opacity(0.35), lineWidth: 0.5))
        }
    }
}

// MARK: - Choices

/// A titled row with a compact native segmented control, and optionally something just before it.
struct ChoiceRow<Option: Hashable, Accessory: View>: View {
    let title: String
    @Binding var selection: Option
    let options: [Option]
    let label: KeyPath<Option, String>
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            accessory()
            Picker(title, selection: $selection) {
                ForEach(options, id: \.self) { Text($0[keyPath: label]).tag($0) }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel(title)
        }
        .frame(height: S.rowHeight)
        .overlay(alignment: .top) { Hairline() }
    }
}

extension ChoiceRow where Accessory == EmptyView {
    init(title: String, selection: Binding<Option>, options: [Option], label: KeyPath<Option, String>) {
        self.init(title: title, selection: selection, options: options, label: label) { EmptyView() }
    }
}

/// A titled row of color swatches (the agent's pointer color).
struct ColorRow: View {
    let title: String
    @Binding var color: RGBA

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Swatches(title: title, color: $color)
        }
        .frame(height: S.rowHeight)
        .overlay(alignment: .top) { Hairline() }
    }
}

/// Six swatches, then a seventh "custom" swatch that opens the native color panel. The selected swatch gets a 2 pt
/// ring; each is a focusable button VoiceOver reads by name.
struct Swatches: View {
    let title: String
    @Binding var color: RGBA
    static let swatches: [(name: String, color: RGBA)] = [
        ("Violet", Brand.violet), ("Ink", RGBA(hex: "#0a0a0a")!), ("White", RGBA(hex: "#ffffff")!),
        ("Cobalt", RGBA(hex: "#2f5bff")!), ("Magenta", RGBA(hex: "#ff2d95")!), ("Orange", RGBA(hex: "#ff8a00")!),
    ]

    var body: some View {
        let custom = !Self.swatches.contains { $0.color.hex == color.hex }
        HStack(spacing: 4) {
            ForEach(Self.swatches, id: \.name) { s in
                Swatch(name: s.name, selected: s.color.hex == color.hex, action: { color = s.color }) {
                    Circle().fill(Color(nsColor: s.color.nsColor))
                }
            }
            // Custom: a color wheel; once chosen, the wheel rings the custom color.
            Swatch(name: "Custom color", selected: custom, action: { ColorPanel.shared.open(color) { color = $0 } }) {
                Circle().fill(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center))
                    .overlay(custom ? Circle().fill(Color(nsColor: color.nsColor)).padding(3) : nil)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

struct Swatch<Fill: View>: View {
    let name: String, selected: Bool, action: () -> Void
    @ViewBuilder let fill: () -> Fill

    var body: some View {
        Button(action: action) {
            fill()
                .overlay(Circle().strokeBorder(P.ink.opacity(0.16), lineWidth: 0.5))  // white on paper, ink on dark paper
                .frame(width: 14, height: 14)
                .padding(3)
                .overlay(Circle().strokeBorder(selected ? P.ink : .clear, lineWidth: 2))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The shared native color panel, reporting to the Color row (sRGB, opaque).
@MainActor final class ColorPanel: NSObject {
    static let shared = ColorPanel()
    private var onChange: ((RGBA) -> Void)?

    func open(_ color: RGBA, onChange: @escaping (RGBA) -> Void) {
        let panel = NSColorPanel.shared
        self.onChange = nil  // setting the color below must not echo back
        panel.showsAlpha = false
        panel.color = color.nsColor
        panel.setTarget(self)
        panel.setAction(#selector(changed(_:)))
        self.onChange = onChange
        panel.orderFront(nil)
    }

    @objc private func changed(_ panel: NSColorPanel) {
        if let c = RGBA(panel.color.cgColor) { onChange?(c.alpha(1)) }
    }
}

// MARK: - Agents

/// Add Other Mouse to each agent (the onboarding rows), and connect Chrome.
struct SettingsAgentsPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Agents").font(P.text(11)).foregroundStyle(P.soft)
                .accessibilityAddTraits(.isHeader)
            AgentsSection(model: model.perms)
            OnDeviceRow(model: model)
            Text("Browsers").font(P.text(11)).foregroundStyle(P.soft)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, S.sectionGap - 4)
            HStack(spacing: 10) {
                Text("Chrome and Firefox")
                Spacer()
                Button("Set Up Browsers…") {
                    OnboardingWindowController.shared.show(step: .browsers, standalone: true)
                }
                .controlSize(.small)
            }
            .frame(height: S.rowHeight)
            .overlay(alignment: .top) { Hairline() }
            .overlay(alignment: .bottom) { Hairline() }
        }
    }
}

// MARK: - Paused

/// Only while paused, under the page tabs (whose Resume button sits just above): the stopped mark and what it means.
struct PausedBanner: View {
    var body: some View {
        HStack(spacing: 10) {
            P.mark(.paused, side: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(P.productName) is paused").font(P.text(13, .medium))
                Text("Agents can't use your Mac until you resume it (\(Pause.hotKeyLabel)).")
                    .font(P.text(11.5)).foregroundStyle(P.soft)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
        .background(P.well, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Footer

/// What is missing, if anything, in one grey line (its "Open" goes to the pane), then version and Reset.
struct Footer: View {
    @ObservedObject var model: SettingsModel
    @State private var confirmReset = false

    var body: some View {
        let p = model.permissions
        let missing = Permission.allCases.filter { !$0.granted(p) }.map(\.title)
        HStack(spacing: 4) {
            if !missing.isEmpty {
                Text(missing.count == 1 ? "\(missing[0]) is off —" : "Both permissions are off —")
                Button("Open") { p.accessibility ? model.openScreenRecording() : model.openAccessibility() }
                    .buttonStyle(.link)
                    .foregroundStyle(P.ink)
                    .accessibilityLabel("Open System Settings for \(missing[0])")
            }
            Spacer()
            Text("·")
            Button(SettingsModel.version) { Support.checkForUpdates() }
                .buttonStyle(.plain)
                .help("Check for Updates")
                .accessibilityLabel("Version \(SettingsModel.version). Check for updates")
            Text("·")
            Button("Reset") { confirmReset = true }
                .buttonStyle(.plain)
                .accessibilityLabel("Reset settings")
        }
        .font(P.text(11))
        .foregroundStyle(P.muted)
        .confirmationDialog("Reset cursor, presence and viewer to their defaults?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { model.resetToDefaults() }
        } message: {
            Text("Anything else in config.json is kept.")
        }
    }
}

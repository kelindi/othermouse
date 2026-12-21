import AppKit
import SwiftUI
import TCUOverlay
import UniformTypeIdentifiers
#if canImport(FoundationModels)
import FoundationModels
#endif

struct OnDeviceSettings: Equatable {
    var enabled = false
    var apps: [String] = []

    static var unavailableReason: String? {
        #if canImport(FoundationModels)
        if #available(macOS 26, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return nil
            case .unavailable(.appleIntelligenceNotEnabled): return "Turn on Apple Intelligence in System Settings."
            case .unavailable(.modelNotReady): return "Apple Intelligence is preparing the model. Try again later."
            default: return "Apple Intelligence is unavailable on this Mac."
            }
        }
        #endif
        return "Requires macOS 26 or later and Apple Intelligence."
    }

    static func read(_ root: [String: Any]) -> Self {
        guard let section = root["onDeviceIntelligence"] as? [String: Any],
              let apps = section["apps"] as? [String] else { return Self() }
        return Self(enabled: section["enabled"] as? Bool == true, apps: Array(Set(apps)).sorted())
    }

    func save(to url: URL) throws {
        var root = try ConfigFile.read(url)
        ConfigFile.set(&root, ["onDeviceIntelligence", "enabled"], enabled)
        ConfigFile.set(&root, ["onDeviceIntelligence", "apps"], apps)
        try ConfigFile.write(root, to: url)
    }
}

extension SettingsModel {
    func updateIntelligence(_ edit: (inout OnDeviceSettings) -> Void) {
        do {
            var next = OnDeviceSettings.read(try ConfigFile.read(configURL))
            edit(&next)
            try next.save(to: configURL)
            intelligence = next
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}

struct OnDeviceRow: View {
    @ObservedObject var model: SettingsModel
    @State private var managing = false
    @State private var issue: String?
    private typealias P = PolicyStyle

    var body: some View {
        let settings = model.intelligence
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("On-device intelligence").font(P.text(13, .medium))
                Spacer()
                Button(settings.apps.isEmpty ? "Choose apps…" : "Apps (\(settings.apps.count))…") {
                    issue = nil
                    managing = true
                }
                .popover(isPresented: $managing) { appList }
                Toggle("On-device intelligence", isOn: Binding(
                    get: { model.intelligence.enabled },
                    set: { enabled in
                        model.updateIntelligence { $0.enabled = enabled }
                        if model.intelligence.enabled && model.intelligence.apps.isEmpty { managing = true }
                    }))
                    .labelsHidden().toggleStyle(.switch)
                    .disabled(model.intelligenceUnavailable != nil && !settings.enabled)
            }
            .controlSize(.small)
            Text(model.intelligenceUnavailable ?? (settings.enabled && settings.apps.isEmpty
                ? "Choose a test app to enable live actions, then reconnect your agent."
                : "For live actions in selected apps, Apple Intelligence chooses between button labels on this Mac. Exact actions skip the model."))
                .font(P.text(11.5)).foregroundStyle(P.soft)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 32, alignment: .topLeading)
        }
        .padding(.vertical, 10)
        .overlay(alignment: .top) { Hairline() }
    }

    private var appList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Allowed apps").font(P.text(13, .semibold))
            Text("Use test apps with reversible actions only. Your agent supplies the allowed buttons. Reconnect the agent after enabling live actions.")
                .font(P.text(12)).foregroundStyle(P.soft).fixedSize(horizontal: false, vertical: true)
            if !model.intelligence.apps.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.intelligence.apps, id: \.self) { id in
                            HStack {
                                Text(NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?
                                    .deletingPathExtension().lastPathComponent ?? id)
                                    .lineLimit(1).truncationMode(.middle).help(id)
                                Spacer()
                                Button {
                                    model.updateIntelligence { $0.apps.removeAll { $0 == id } }
                                } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.plain).accessibilityLabel("Remove \(id)")
                            }.frame(height: 30)
                        }
                    }
                }.frame(height: CGFloat(min(5, model.intelligence.apps.count)) * 30)
            }
            if let issue { Text(issue).font(P.text(11)).foregroundStyle(P.red) }
            HStack {
                Button("Add app…") { chooseApp() }
                Spacer()
                Button("Done") { managing = false }.keyboardShortcut(.defaultAction)
            }
        }.padding(16).frame(width: 306)
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.prompt = "Add"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let id = Bundle(url: url)?.bundleIdentifier, !id.isEmpty,
              AppPolicy.supportsLive(id), !TCUConfig.load(from: model.configURL).deniedApps.contains(id) else {
            issue = "This app is unavailable for live actions."
            return
        }
        issue = nil
        model.updateIntelligence { if !$0.apps.contains(id) { $0.apps.append(id); $0.apps.sort() } }
    }
}

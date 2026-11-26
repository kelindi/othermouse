import AppKit
import TCUPolicy
import TCUProtocol

/// The status item's state and its Computer History menu items.
@MainActor
public enum HistoryStatusMenu {
    public static func state(history: HistoryService = .shared, now: Date = Date()) -> ComputerUseIPCStatusItemMenuState {
        typealias M = ComputerUseIPCStatusItemMenuState
        var seen = Set<String>()
        let active = PolicyEngine.shared.activeSessions.map(\.app)
            .filter { seen.insert($0.bundleIdentifier).inserted }
            .map { M.Application(id: $0.bundleIdentifier, name: $0.displayName, bundleIdentifier: $0.bundleIdentifier,
                                 bundleURL: URL(fileURLWithPath: $0.appPath).absoluteString) }
        let filter = ObservationFilter(settings: history.settings.observation)
        let recent = history.recentApps
            .filter { now.timeIntervalSince($0.value.endedAt ?? now) < 86_400 }
            .sorted { $0.value.startedAt > $1.value.startedAt }
            .map { id, s in
                M.RecentApplication(
                    id: id, name: s.name, bundleIdentifier: id, bundleURL: s.bundleURL.map { URL(fileURLWithPath: $0).absoluteString },
                    isExcluded: filter.isAppExcluded(id),
                    lastSession: M.ApplicationSession(startedAt: EventStreamTime.string(s.startedAt),
                                                      endedAt: s.endedAt.map(EventStreamTime.string), canClearHistory: s.recorded),
                    domains: s.domains.map { M.RecentDomain(domain: $0, isExcluded: filter.isDomainExcluded($0)) })
            }
        return M(computerUse: M.ComputerUse(activeApplications: active),
                 computerHistory: M.ComputerHistory(
                    state: history.currentState,
                    canClearHistory: M.HistoryAvailability(lastTenMinutes: history.hasEvents(since: now.addingTimeInterval(-600)),
                                                           lastHour: history.hasEvents(since: now.addingTimeInterval(-3600)),
                                                           lastDay: history.hasEvents(since: now.addingTimeInterval(-86_400))),
                    recentApplications: recent))
    }

    /// Menu items to insert into the status item's menu (StatusItemController in TCUPolicy calls this when
    /// its menu opens).
    public static func items() -> [NSMenuItem] {
        let history = HistoryService.shared
        let state = Self.state()
        var items: [NSMenuItem] = [.separator()]
        let title: String
        switch state.computerHistory.state {
        case .stopped: title = "Computer History: Off"
        case .running: title = "Computer History: Recording"
        case .paused:
            if let until = history.state.pausedUntil.flatMap(EventStreamTime.date) {
                title = "Computer History: Paused until " + until.formatted(date: .omitted, time: .shortened)
            } else { title = "Computer History: Paused" }
        }
        items.append(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
        switch state.computerHistory.state {
        case .stopped:
            items.append(item("Turn On Computer History", #selector(Actions.start)))
        case .running:
            let pause = NSMenuItem(title: "Pause", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.addItem(item("For 30 Minutes", #selector(Actions.pause(_:)), "thirty_minutes"))
            sub.addItem(item("For 1 Hour", #selector(Actions.pause(_:)), "one_hour"))
            sub.addItem(item("Until Tomorrow", #selector(Actions.pause(_:)), "until_tomorrow"))
            pause.submenu = sub
            items.append(pause)
            items.append(item("Turn Off Computer History", #selector(Actions.stop)))
        case .paused:
            items.append(item("Resume", #selector(Actions.resume)))
            items.append(item("Turn Off Computer History", #selector(Actions.stop)))
        }
        let clear = NSMenuItem(title: "Clear History", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false
        let can = state.computerHistory.canClearHistory
        for (label, scope, enabled) in [("Last 10 Minutes", "last_ten_minutes", can.lastTenMinutes),
                                        ("Last Hour", "last_hour", can.lastHour), ("Last Day", "last_day", can.lastDay)] {
            let i = item(label, #selector(Actions.clear(_:)), scope)
            i.isEnabled = enabled
            sub.addItem(i)
        }
        sub.addItem(.separator())
        sub.addItem(item("All History…", #selector(Actions.clearAll)))
        clear.submenu = sub
        items.append(clear)
        items.append(item("Open Memories Folder", #selector(Actions.openMemories)))
        return items
    }

    private static func item(_ title: String, _ action: Selector, _ value: String? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = Actions.shared
        i.representedObject = value
        return i
    }

    @MainActor final class Actions: NSObject {
        static let shared = Actions()
        @objc func start() { HistoryService.shared.start() }
        @objc func stop() { HistoryService.shared.stop() }
        @objc func resume() { _ = try? HistoryService.shared.resume() }
        @objc func pause(_ sender: NSMenuItem) {
            let d = (sender.representedObject as? String).flatMap(ComputerUseIPCHistoryPauseRequest.Duration.init(rawValue:))
            _ = try? HistoryService.shared.pause(d)
        }
        @objc func clear(_ sender: NSMenuItem) {
            guard let scope = (sender.representedObject as? String).flatMap(ComputerUseIPCHistoryClearRequest.Scope.init(rawValue:)) else { return }
            try? HistoryService.shared.clear(ComputerUseIPCHistoryClearRequest(scope: scope))
        }
        @objc func clearAll() {
            let alert = NSAlert()
            alert.messageText = "Clear all Computer History?"
            alert.informativeText = "This deletes every recorded event and every memory written from them."
            alert.addButton(withTitle: "Clear All")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                try? HistoryService.shared.clear(ComputerUseIPCHistoryClearRequest(scope: .all))
            }
        }
        @objc func openMemories() {
            let url = HistoryService.shared.memoriesRoot
            EventStreamFiles.makeDirectory(url)
            ExpectedActivations.shared.expect(bundleID: "com.apple.finder", for: 5)  // the focus guard leaves it in front
            NSWorkspace.shared.open(url)
        }
    }
}

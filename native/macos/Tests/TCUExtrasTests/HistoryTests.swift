import Foundation
import TCUProtocol
import Testing
@testable import TCUExtras

// History: synthetic event streams only, temp roots only.

private let ipcDir = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("testdata/ipc")

private func roundTrips<T: Codable>(_ type: T.Type, _ value: Any) throws -> Bool {
    let decoded = try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: value))
    let again = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded))
    return NSDictionary(dictionary: ["v": again]).isEqual(to: ["v": value])
}

private func check<R: TCURequest>(_ type: R.Type) throws {
    let file = ipcDir.appendingPathComponent(R.typeName + ".json")
    let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    #expect(try roundTrips(R.self, fixture["request"]!), "request \(R.typeName)")
    #expect(try roundTrips(R.Response.self, fixture["response"]!), "response \(R.typeName)")
}

@Test func historyFixturesRoundTrip() throws {
    try check(ComputerUseIPCHistoryStartRequest.self)
    try check(ComputerUseIPCHistoryStopRequest.self)
    try check(ComputerUseIPCHistoryStatusRequest.self)
    try check(ComputerUseIPCHistoryResumeRequest.self)
    try check(ComputerUseIPCHistoryPauseRequest.self)
    try check(ComputerUseIPCHistoryGetSettingsRequest.self)
    try check(ComputerUseIPCHistoryUpdateSettingsRequest.self)
    try check(ComputerUseIPCHistoryUpdateObservationPolicyRequest.self)
    try check(ComputerUseIPCHistoryClearRequest.self)
    try check(ComputerUseIPCEventStreamStartRequest.self)
    try check(ComputerUseIPCEventStreamStatusRequest.self)
    try check(ComputerUseIPCEventStreamStopRequest.self)
    try check(ComputerUseIPCStatusItemMenuStateRequest.self)
}

private func tempRoot() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-history-test-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

/// Two minutes of scripted desktop activity covering every exclusion rule.
private struct Script {
    var t: Date
    var out: [Observation] = []
    let textEdit = EventRecord.App(bundleID: "com.apple.TextEdit", name: "TextEdit", pid: 101)
    let chrome = EventRecord.App(bundleID: "com.google.Chrome", name: "Google Chrome", pid: 102)
    let onePassword = EventRecord.App(bundleID: "com.1password.1password", name: "1Password", pid: 103)
    let blocked = EventRecord.App(bundleID: "com.example.blocked", name: "Blocked", pid: 104)

    mutating func at(_ seconds: TimeInterval, _ app: EventRecord.App, _ window: EventRecord.Window, secure: Bool = false, _ payload: Observation.Payload) {
        out.append(Observation(time: t.addingTimeInterval(seconds), app: app, window: window, secureInput: secure, payload: payload))
    }
    mutating func type(_ start: TimeInterval, _ app: EventRecord.App, _ window: EventRecord.Window, secure: Bool = false, _ text: String) {
        for (i, c) in text.enumerated() { at(start + Double(i) * 0.1, app, window, secure: secure, .text(String(c))) }
    }

    static func twoMinutes(from t0: Date) -> Script {
        var s = Script(t: t0)
        let notes = EventRecord.Window(title: "Notes.txt", url: nil)
        let login = EventRecord.Window(title: "Sign in – Example", url: "https://www.example.com/login")
        let incognito = EventRecord.Window(title: "New Tab - Google Chrome (Incognito)", url: "https://www.google.com/")
        let bank = EventRecord.Window(title: "Accounts", url: "https://online.bank.example/accounts")
        let vault = EventRecord.Window(title: "1Password", url: nil)
        s.at(0, s.textEdit, notes, .appActivated)
        s.type(1, s.textEdit, notes, "hello world")
        s.at(5, s.textEdit, notes, .shortcut("cmd+s"))
        s.at(10, s.chrome, login, .appActivated)
        s.at(11, s.chrome, login, .mouseDown(button: "left", clickCount: 1, x: 400, y: 300))
        s.type(12, s.chrome, login, "user@example.com")
        s.at(14, s.chrome, login, .text("\t"))
        s.type(15, s.chrome, login, secure: true, "hunter2-secret")
        s.at(17, s.chrome, login, secure: true, .text("\n"))
        s.at(30, s.chrome, incognito, .windowChanged)
        s.type(31, s.chrome, incognito, "private-search-term")
        s.at(35, s.chrome, incognito, .axSnapshot(focusedRole: "AXTextField", text: "incognito page text"))
        s.at(50, s.onePassword, vault, .appActivated)
        s.type(51, s.onePassword, vault, "vault-secret")
        s.at(55, s.onePassword, vault, .axSnapshot(focusedRole: nil, text: "vault-content"))
        s.at(60, s.blocked, EventRecord.Window(title: "Blocked doc", url: nil), .appActivated)
        s.type(61, s.blocked, EventRecord.Window(title: "Blocked doc", url: nil), "blocked-text")
        s.at(65, s.blocked, EventRecord.Window(title: "Blocked doc", url: nil), .mouseDown(button: "left", clickCount: 2, x: 1, y: 2))
        s.at(70, s.chrome, bank, .appActivated)
        s.type(71, s.chrome, bank, "bank-text")
        s.at(75, s.chrome, bank, .selection("bank-selection"))
        s.at(90, s.textEdit, notes, .appActivated)
        s.type(91, s.textEdit, notes, "byee")
        s.at(91.5, s.textEdit, notes, .backspace)
        s.at(100, s.textEdit, notes, .selection("hello"))
        s.at(105, s.textEdit, notes, .axSnapshot(focusedRole: "AXTextArea", text: "hello world bye"))
        return s
    }
}

@MainActor @Test func twoMinutesOfActivityHonourExclusionsAndClear() throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let history = HistoryService(root: root)
    _ = history.updatePolicy(ObservationRule(scope: .app, bundleID: "com.example.blocked"), observe: false)
    _ = history.updatePolicy(ObservationRule(scope: .url, urlDomain: "bank.example"), observe: false)
    let t0 = Date().addingTimeInterval(-120)
    #expect(history.status().state == .stopped)
    history.ingest(Observation(time: t0, payload: .text("ignored while off")))
    #expect(history.start(now: t0).state == .running)
    for o in Script.twoMinutes(from: t0).out { history.ingest(o) }
    history.tick(t0.addingTimeInterval(119))

    let status = history.status()
    let eventsPath = try #require(status.currentSegmentEventsPath)
    #expect(eventsPath.hasPrefix(root.appendingPathComponent("segments").path))
    let events = read(URL(fileURLWithPath: eventsPath))
    let records = events.split(separator: "\n").map { try! JSONDecoder().decode(EventRecord.self, from: Data($0.utf8)) }
    #expect(records.contains { $0.keyboard?.text == "hello world" })
    #expect(records.contains { $0.keyboard?.text == "user@example.com\t" })
    #expect(records.contains { $0.keyboard?.text == "bye" })
    #expect(records.contains { $0.keyboard?.shortcut == "cmd+s" })
    #expect(records.contains { $0.selection?.text == "hello" })
    #expect(records.contains { $0.kind == .ax && $0.ax?.text == "hello world bye" })
    for secret in ["ignored while off", "hunter2", "secret", "private-search-term", "incognito page text", "Incognito", "vault",
                   "1password", "blocked", "Blocked", "bank"] {
        #expect(!events.contains(secret), "events.jsonl leaked \(secret)")
    }
    let suppressed = read(URL(fileURLWithPath: try #require(status.suppressedEventsPath)))
    for reason in ["secureInput", "privateBrowsingExcluded", "applicationExcluded", "urlExcluded"] {
        #expect(suppressed.contains("\"reason\":\"\(reason)\""), "no \(reason) suppression logged")
    }
    for secret in ["hunter2", "private-search", "vault", "blocked-text", "bank", "com.1password", "com.example.blocked"] {
        #expect(!suppressed.contains(secret), "suppressed.jsonl leaked \(secret)")
    }

    // A memory covering the window goes with it.
    let memories = root.appendingPathComponent("memories")
    try FileManager.default.createDirectory(at: memories, withIntermediateDirectories: true)
    let memory = memories.appendingPathComponent("2026-11-09T10-00-00-abcd-10min-notes.md")
    try "---\nkind: 10min\nstart: \(EventStreamTime.string(t0))\nend: \(EventStreamTime.string(t0.addingTimeInterval(600)))\ntitle: Notes\n---\nbody\n"
        .write(to: memory, atomically: true, encoding: .utf8)
    let old = memories.appendingPathComponent("2026-11-01T10-00-00-abcd-10min-old.md")
    try "---\nstart: 2026-11-01T10:00:00.000Z\nend: 2026-11-01T10:10:00.000Z\n---\nold\n".write(to: old, atomically: true, encoding: .utf8)

    #expect(history.hasEvents(since: Date().addingTimeInterval(-600)))
    try history.clear(ComputerUseIPCHistoryClearRequest(scope: .lastTenMinutes))
    #expect(history.segmentDirectories().isEmpty)
    #expect(!history.hasEvents(since: Date().addingTimeInterval(-86_400)))
    #expect(!FileManager.default.fileExists(atPath: memory.path))
    #expect(FileManager.default.fileExists(atPath: old.path))

    // Recording continues into a fresh segment after the clear.
    history.ingest(Observation(time: Date(), app: Script(t: t0).textEdit, payload: .shortcut("cmd+n")))
    #expect(history.segmentDirectories().count == 1)
}

@MainActor @Test func segmentsRotateEveryTenMinutesAndClearByInterval() throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let history = HistoryService(root: root)
    let t0 = Date().addingTimeInterval(-3600)
    history.start(now: t0)
    let app = EventRecord.App(bundleID: "com.apple.TextEdit", name: "TextEdit", pid: 1)
    for minute in stride(from: 0.0, to: 25, by: 1) {
        history.ingest(Observation(time: t0.addingTimeInterval(minute * 60), app: app, payload: .shortcut("cmd+\(Int(minute))")))
    }
    history.tick(t0.addingTimeInterval(31 * 60))
    let dirs = history.segmentDirectories()
    #expect(dirs.count == 3)
    let meta = try #require(EventStreamFiles.readJSON(HistoryService.SegmentMetadata.self, from: dirs[0].appendingPathComponent("metadata.json")))
    #expect(meta.eventCount == 10)
    #expect(abs(try #require(meta.endedAt.flatMap(EventStreamTime.date)).timeIntervalSince(t0.addingTimeInterval(600))) < 0.002)
    #expect(history.status().currentSegmentEventsPath == nil) // closed by tick, reopened lazily

    // Clearing minutes 5…14 trims the first two segments.
    try history.clear(ComputerUseIPCHistoryClearRequest(
        scope: .interval, interval: .init(start: t0.addingTimeInterval(5 * 60), end: t0.addingTimeInterval(14 * 60 + 30))))
    let after = history.segmentDirectories().map { read($0.appendingPathComponent("events.jsonl")).split(separator: "\n").count }
    #expect(after == [5, 5, 5])
    #expect(throws: ServiceError.self) { try history.clear(ComputerUseIPCHistoryClearRequest(scope: .interval)) }
    try history.clear(ComputerUseIPCHistoryClearRequest(scope: .all))
    #expect(history.segmentDirectories().isEmpty)
}

@MainActor @Test func pauseResumeStopPersist() throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let history = HistoryService(root: root)
    #expect(throws: ServiceError.self) { try history.pause(.oneHour) }
    #expect(throws: ServiceError.self) { try history.resume() }
    history.start()
    let paused = try history.pause(.thirtyMinutes)
    #expect(paused.state == .paused)
    #expect(HistoryService(root: root).currentState == .paused) // persisted
    history.ingest(Observation(time: Date(), app: .init(bundleID: "a", name: "A", pid: 1), payload: .shortcut("cmd+a")))
    #expect(history.segmentDirectories().isEmpty)
    #expect(try history.pause(nil).state == .paused)
    #expect(try history.resume().state == .running)
    let stopped = history.stop()
    #expect(stopped.state == .stopped && stopped.endedAt != nil)
    #expect(HistoryService(root: root).currentState == .stopped)
    let until = try { history.start(); return try history.pause(.untilTomorrow) }()
    #expect(until.state == .paused)
    #expect(history.state.pausedUntil.flatMap(EventStreamTime.date).map { Calendar.current.isDateInTomorrow($0) } == true)
}

@MainActor @Test func observationPolicyAndSettings() {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let history = HistoryService(root: root)
    var s = history.updatePolicy(ObservationRule(scope: .url, urlDomain: "example.com"), observe: false)
    #expect(s.observation.blocklist == [ObservationRule(scope: .url, urlDomain: "example.com")])
    s = history.updatePolicy(ObservationRule(scope: .url, urlDomain: "example.com"), observe: true)
    #expect(s.observation.blocklist.isEmpty && s.observation.allowlist.count == 1)
    let filter = ObservationFilter(settings: ObservationSettings(defaultApplicationBehavior: .doNotObserve, defaultURLBehavior: .observe,
                                                                 allowlist: [.init(scope: .app, bundleID: "com.apple.TextEdit")],
                                                                 blocklist: [.init(scope: .url, urlDomain: "bank.example")]))
    #expect(!filter.isAppExcluded("com.apple.TextEdit"))
    #expect(filter.isAppExcluded("com.apple.Notes"))
    #expect(filter.isAppExcluded("com.apple.Passwords"))
    #expect(filter.isDomainExcluded("online.bank.example"))
    #expect(!filter.isDomainExcluded("notbank.example"))
    #expect(HistoryService(root: root).settings == s) // persisted
}

@MainActor @Test func menuStateReportsRecentApps() {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let history = HistoryService(root: root)
    history.start()
    let now = Date()
    history.ingest(Observation(time: now.addingTimeInterval(-30), app: .init(bundleID: "com.google.Chrome", name: "Google Chrome", pid: 2),
                               window: .init(title: "Docs", url: "https://docs.example.com/a"), payload: .appActivated))
    history.ingest(Observation(time: now.addingTimeInterval(-10), app: .init(bundleID: "com.apple.TextEdit", name: "TextEdit", pid: 3),
                               payload: .appActivated))
    history.ingest(Observation(time: now.addingTimeInterval(-20), app: .init(bundleID: "com.google.Chrome", name: "Google Chrome", pid: 2),
                               window: .init(title: "Secret - Google Chrome (Incognito)", url: "https://hidden.example/"), payload: .windowChanged))
    let state = HistoryStatusMenu.state(history: history, now: now)
    #expect(state.computerHistory.state == .running)
    #expect(state.computerHistory.canClearHistory.lastTenMinutes)
    #expect(state.computerHistory.recentApplications.map(\.id) == ["com.apple.TextEdit", "com.google.Chrome"])
    let chrome = state.computerHistory.recentApplications[1]
    #expect(chrome.domains == [.init(domain: "docs.example.com", isExcluded: false)])
    #expect(chrome.lastSession.endedAt != nil && chrome.lastSession.canClearHistory)
}

@MainActor @Test func recordAndReplaySessionLifecycle() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let rr = RecordReplayService(root: root, source: nil, controls: nil)
    rr.settings = { ObservationSettings(blocklist: [.init(scope: .app, bundleID: "com.example.blocked")]) }
    #expect(rr.status() == ComputerUseIPCEventStreamSessionStatus(isRecording: false, maxDurationSeconds: 1800))

    let started = rr.start()
    #expect(started.isRecording && started.endReason == nil && started.maxDurationSeconds == 1800)
    #expect(rr.start().sessionID == started.sessionID) // idempotent
    let dir = URL(fileURLWithPath: try #require(started.sessionDirectoryPath))
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("metadata.json").path))
    let app = EventRecord.App(bundleID: "com.apple.TextEdit", name: "TextEdit", pid: 1)
    rr.ingest(Observation(time: Date(), app: app, payload: .appActivated))
    for c in "demo" { rr.ingest(Observation(time: Date(), app: app, payload: .text(String(c)))) }
    rr.ingest(Observation(time: Date(), app: .init(bundleID: "com.example.blocked", name: "B", pid: 2), payload: .text("x")))
    rr.ingest(Observation(time: Date(), app: app, secureInput: true, payload: .text("p")))

    let stopped = rr.stop(.toolStopped)
    #expect(!stopped.isRecording && stopped.endReason == .toolStopped && stopped.endedAt != nil)
    #expect(stopped.sessionID == started.sessionID)
    #expect(rr.status() == stopped)
    let events = read(URL(fileURLWithPath: try #require(stopped.eventsPath)))
    #expect(events.contains("\"text\":\"demo\""))
    #expect(!events.contains("com.example.blocked"))
    #expect(read(URL(fileURLWithPath: try #require(stopped.suppressedEventsPath))).contains("secureInput"))
    let meta = read(URL(fileURLWithPath: try #require(stopped.metadataPath)))
    #expect(meta.contains("\"endReason\" : \"tool_stopped\"") && meta.contains("\"eventCount\" : 2"))
    #expect(rr.stop(.toolStopped) == stopped) // stopping twice is a no-op

    // Discard removes the session's files.
    let discarded = rr.start()
    let cancelled = rr.stop(.recordingControlsCancelled)
    #expect(cancelled.endReason == .recordingControlsCancelled && cancelled.eventsPath == nil)
    #expect(!FileManager.default.fileExists(atPath: try #require(discarded.sessionDirectoryPath)))

    // The duration cap ends the session by itself.
    rr.maxDuration = 0.2
    _ = rr.start()
    try await Task.sleep(for: .seconds(0.6))
    #expect(rr.status().isRecording == false)
    #expect(rr.status().endReason == .maxDuration)
}

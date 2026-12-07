import Foundation
import TCUProtocol
import Testing
@testable import TCUExtras

// Record & Replay and its recorder core: synthetic event streams only, temp roots only.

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

@Test func recordReplayFixturesRoundTrip() throws {
    try check(ComputerUseIPCEventStreamStartRequest.self)
    try check(ComputerUseIPCEventStreamStatusRequest.self)
    try check(ComputerUseIPCEventStreamStopRequest.self)
}

private func tempRoot() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tcu-record-test-\(UUID().uuidString)")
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
        s.at(90, s.textEdit, notes, .appActivated)
        s.type(91, s.textEdit, notes, "byee")
        s.at(91.5, s.textEdit, notes, .backspace)
        s.at(100, s.textEdit, notes, .selection("hello"))
        s.at(105, s.textEdit, notes, .axSnapshot(focusedRole: "AXTextArea", text: "hello world bye"))
        return s
    }
}

@MainActor @Test func twoMinutesOfActivityHonourExclusions() throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let rr = RecordReplayService(root: root, source: nil, controls: nil)
    let t0 = Date().addingTimeInterval(-120)
    rr.ingest(Observation(time: t0, payload: .text("ignored while off")))
    _ = rr.start(now: t0)
    for o in Script.twoMinutes(from: t0).out { rr.ingest(o) }
    let status = rr.stop(.toolStopped)

    let events = read(URL(fileURLWithPath: try #require(status.eventsPath)))
    let records = events.split(separator: "\n").map { try! JSONDecoder().decode(EventRecord.self, from: Data($0.utf8)) }
    #expect(records.contains { $0.keyboard?.text == "hello world" })
    #expect(records.contains { $0.keyboard?.text == "user@example.com\t" })
    #expect(records.contains { $0.keyboard?.text == "bye" })
    #expect(records.contains { $0.keyboard?.shortcut == "cmd+s" })
    #expect(records.contains { $0.selection?.text == "hello" })
    #expect(records.contains { $0.kind == .ax && $0.ax?.text == "hello world bye" })
    for secret in ["ignored while off", "hunter2", "secret", "private-search-term", "incognito page text", "Incognito", "vault",
                   "1password"] {
        #expect(!events.contains(secret), "events.jsonl leaked \(secret)")
    }
    let suppressed = read(URL(fileURLWithPath: try #require(status.suppressedEventsPath)))
    for reason in ["secureInput", "privateBrowsingExcluded", "applicationExcluded"] {
        #expect(suppressed.contains("\"reason\":\"\(reason)\""), "no \(reason) suppression logged")
    }
    for secret in ["hunter2", "private-search", "vault", "com.1password"] {
        #expect(!suppressed.contains(secret), "suppressed.jsonl leaked \(secret)")
    }
}

@MainActor @Test func recordAndReplaySessionLifecycle() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let rr = RecordReplayService(root: root, source: nil, controls: nil)
    #expect(rr.status() == ComputerUseIPCEventStreamSessionStatus(isRecording: false, maxDurationSeconds: 1800))

    let started = rr.start()
    #expect(started.isRecording && started.endReason == nil && started.maxDurationSeconds == 1800)
    #expect(rr.start().sessionID == started.sessionID) // idempotent
    let dir = URL(fileURLWithPath: try #require(started.sessionDirectoryPath))
    #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("metadata.json").path))
    let app = EventRecord.App(bundleID: "com.apple.TextEdit", name: "TextEdit", pid: 1)
    rr.ingest(Observation(time: Date(), app: app, payload: .appActivated))
    for c in "demo" { rr.ingest(Observation(time: Date(), app: app, payload: .text(String(c)))) }
    rr.ingest(Observation(time: Date(), app: .init(bundleID: "com.1password.1password", name: "1Password", pid: 2), payload: .text("x")))
    rr.ingest(Observation(time: Date(), app: app, secureInput: true, payload: .text("p")))

    let stopped = rr.stop(.toolStopped)
    #expect(!stopped.isRecording && stopped.endReason == .toolStopped && stopped.endedAt != nil)
    #expect(stopped.sessionID == started.sessionID)
    #expect(rr.status() == stopped)
    let events = read(URL(fileURLWithPath: try #require(stopped.eventsPath)))
    #expect(events.contains("\"text\":\"demo\""))
    #expect(!events.contains("com.1password"))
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

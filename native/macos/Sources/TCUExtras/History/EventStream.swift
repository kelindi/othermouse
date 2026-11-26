import Foundation
import TCUPolicy

// The recorder core shared by Computer History and Record & Replay. It is pure: live
// sources (LiveEventSource.swift) and tests feed it `Observation`s with their own timestamps.

/// One line of `events.jsonl`. Exactly one payload field matches `kind`; `app`/`window` give the context.
public struct EventRecord: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case app, window, mouse, keyboard, selection, ax, diagnostic }
    public struct App: Codable, Sendable, Equatable { public var bundleID: String?; public var name: String?; public var pid: Int32? }
    public struct Window: Codable, Sendable, Equatable { public var title: String?; public var url: String? }
    public struct Mouse: Codable, Sendable, Equatable { public var button: String; public var clickCount: Int; public var x: Double; public var y: Double }
    /// A chord (`cmd+shift+t`) or a burst of typed text, never both.
    public struct Keyboard: Codable, Sendable, Equatable { public var shortcut: String?; public var text: String? }
    public struct Selection: Codable, Sendable, Equatable { public var text: String }
    public struct AX: Codable, Sendable, Equatable { public var focusedRole: String?; public var text: String }
    public struct Diagnostic: Codable, Sendable, Equatable { public var message: String }

    public var id: String
    public var timestamp: String
    public var kind: Kind
    public var app: App?
    public var window: Window?
    public var mouse: Mouse?
    public var keyboard: Keyboard?
    public var selection: Selection?
    public var ax: AX?
    public var diagnostic: Diagnostic?
}

/// One line of `suppressed.jsonl`: that something was dropped and why, never what.
public struct SuppressedRecord: Codable, Sendable, Equatable {
    public enum Reason: String, Codable, Sendable {
        case applicationExcluded, privateBrowsingExcluded, urlExcluded, secureInput
    }
    public var timestamp: String
    public var kind: EventRecord.Kind
    public var reason: Reason
}

/// What a live source (or a test) saw. `secureInput` is true while secure event input is on or the focused
/// element is a secure text field.
public struct Observation: Sendable {
    public enum Payload: Sendable {
        case appActivated
        case windowChanged
        case mouseDown(button: String, clickCount: Int, x: Double, y: Double)
        case shortcut(String)
        case text(String)
        case backspace
        case selection(String)
        case axSnapshot(focusedRole: String?, text: String)
        case diagnostic(String)
    }
    public var time: Date
    public var app: EventRecord.App?
    public var window: EventRecord.Window?
    public var secureInput: Bool
    public var payload: Payload
    public init(time: Date, app: EventRecord.App? = nil, window: EventRecord.Window? = nil, secureInput: Bool = false,
                payload: Payload) {
        self.time = time; self.app = app; self.window = window; self.secureInput = secureInput; self.payload = payload
    }

    var kind: EventRecord.Kind {
        switch payload {
        case .appActivated: .app
        case .windowChanged: .window
        case .mouseDown: .mouse
        case .shortcut, .text, .backspace: .keyboard
        case .selection: .selection
        case .axSnapshot: .ax
        case .diagnostic: .diagnostic
        }
    }
}

public enum EventStreamTime {
    static let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    public static func string(_ date: Date) -> String { date.formatted(iso) }
    public static func date(_ string: String) -> Date? { try? Date(string, strategy: iso) }
    /// Local `yyyy-MM-dd'T'HH-mm-ss`, the prefix of segment, session and memory names.
    public static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return f.string(from: date)
    }
    static func hex4() -> String { String(format: "%04x", UInt16.random(in: .min ... .max)) }
}

/// Exclusion rules: built-in never-record apps, user settings, private windows, secure input.
public struct ObservationFilter: Sendable {
    public var settings: ObservationSettings
    /// Title fragments that mark private-browsing windows. English fragments only; add localized
    /// ones (Safari "Privat", "Privé"…) when someone needs them.
    public static let privateFragments = ["Private", "Incognito", "InPrivate"]
    /// Password managers, system auth UI and tcu itself are never recorded, whatever the settings say.
    public static let alwaysExcluded: Set<String> = AppPolicy.neverRecorded.union(AppPolicy.systemSecurity).union(["com.othermouse.app"])

    public init(settings: ObservationSettings) { self.settings = settings }

    public func isAppExcluded(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        if Self.alwaysExcluded.contains(bundleID) { return true }
        if settings.blocklist.contains(where: { $0.scope == .app && $0.bundleID == bundleID }) { return true }
        if settings.allowlist.contains(where: { $0.scope == .app && $0.bundleID == bundleID }) { return false }
        return settings.defaultApplicationBehavior == .doNotObserve
    }

    public func isDomainExcluded(_ host: String) -> Bool {
        func matches(_ rule: ObservationRule) -> Bool {
            guard rule.scope == .url, let domain = rule.urlDomain?.lowercased(), !domain.isEmpty else { return false }
            return host == domain || host.hasSuffix("." + domain)
        }
        if settings.blocklist.contains(where: matches) { return true }
        if settings.allowlist.contains(where: matches) { return false }
        return settings.defaultURLBehavior == .doNotObserve
    }

    public static func host(of url: String?) -> String? {
        guard let url, let host = URL(string: url)?.host?.lowercased() else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    public func suppression(for o: Observation) -> SuppressedRecord.Reason? {
        if case .diagnostic = o.payload { return nil }
        if isAppExcluded(o.app?.bundleID) { return .applicationExcluded }
        if let title = o.window?.title, Self.privateFragments.contains(where: title.contains) { return .privateBrowsingExcluded }
        if let host = Self.host(of: o.window?.url), isDomainExcluded(host) { return .urlExcluded }
        if o.secureInput {
            switch o.payload {
            case .text, .backspace, .shortcut, .selection, .axSnapshot: return .secureInput
            default: break
            }
        }
        return nil
    }
}

/// Observations → records. Typed characters are collected into one `keyboard.text` record per burst, flushed
/// after `typingIdle` seconds, on any other event (suppressed ones included), or on an app/window change.
public final class EventStreamPipeline {
    public var filter: ObservationFilter
    public static let typingIdle: TimeInterval = 2
    public static let suppressedLogInterval: TimeInterval = 10
    static let maxText = 4000

    private let emit: (EventRecord) -> Void
    private let suppress: (SuppressedRecord) -> Void
    private var typing: (first: Date, last: Date, text: String, app: EventRecord.App?, window: EventRecord.Window?)?
    private var lastSuppressed: [SuppressedRecord.Reason: Date] = [:]
    private var lastSelection: String?

    public init(settings: ObservationSettings, emit: @escaping (EventRecord) -> Void,
                suppress: @escaping (SuppressedRecord) -> Void) {
        filter = ObservationFilter(settings: settings)
        self.emit = emit
        self.suppress = suppress
    }

    public func ingest(_ o: Observation) {
        if let reason = filter.suppression(for: o) {
            flush()
            if lastSuppressed[reason].map({ o.time.timeIntervalSince($0) >= Self.suppressedLogInterval }) ?? true {
                lastSuppressed[reason] = o.time
                suppress(SuppressedRecord(timestamp: EventStreamTime.string(o.time), kind: o.kind, reason: reason))
            }
            return
        }
        switch o.payload {
        case .text(let s):
            if let t = typing, t.app?.bundleID == o.app?.bundleID, t.window == o.window,
               o.time.timeIntervalSince(t.last) < Self.typingIdle {
                typing = (t.first, o.time, t.text + s, t.app, t.window)
            } else {
                flush()
                typing = (o.time, o.time, s, o.app, o.window)
            }
            return
        case .backspace:
            if var t = typing, !t.text.isEmpty { t.text.removeLast(); t.last = o.time; typing = t }
            return
        default:
            flush()
        }
        var r = record(o.time, o.kind, o.app, o.window)
        switch o.payload {
        case .appActivated, .windowChanged: break
        case .mouseDown(let button, let count, let x, let y): r.mouse = .init(button: button, clickCount: count, x: x, y: y)
        case .shortcut(let chord): r.keyboard = .init(shortcut: chord, text: nil)
        case .selection(let text):
            guard text != lastSelection else { return }
            lastSelection = text
            r.selection = .init(text: String(text.prefix(Self.maxText)))
        case .axSnapshot(let role, let text): r.ax = .init(focusedRole: role, text: String(text.prefix(Self.maxText)))
        case .diagnostic(let message): r.diagnostic = .init(message: message)
        case .text, .backspace: return
        }
        emit(r)
    }

    /// Flushes a typing burst that has been idle for `typingIdle`. Live sources call this every second.
    public func tick(_ now: Date) {
        if let t = typing, now.timeIntervalSince(t.last) >= Self.typingIdle { flush() }
    }

    public func flush() {
        guard let t = typing else { return }
        typing = nil
        guard !t.text.isEmpty else { return }
        var r = record(t.first, .keyboard, t.app, t.window)
        r.keyboard = .init(shortcut: nil, text: String(t.text.prefix(Self.maxText)))
        emit(r)
    }

    private func record(_ time: Date, _ kind: EventRecord.Kind, _ app: EventRecord.App?, _ window: EventRecord.Window?) -> EventRecord {
        EventRecord(id: UUID().uuidString.lowercased(), timestamp: EventStreamTime.string(time), kind: kind, app: app, window: window)
    }
}

/// Append-only JSONL file.
final class JSONLWriter {
    let url: URL
    private var handle: FileHandle?
    private let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return e }()

    init(_ url: URL) { self.url = url }

    func append<T: Encodable>(_ value: T) {
        guard var line = try? encoder.encode(value) else { return }
        line.append(0x0A)
        if handle == nil {
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            handle = try? FileHandle(forWritingTo: url)
            _ = try? handle?.seekToEnd()
        }
        try? handle?.write(contentsOf: line)
    }

    func close() { try? handle?.close(); handle = nil }
}

enum EventStreamFiles {
    static func tcuHome() -> URL {
        if let home = ProcessInfo.processInfo.environment["TCU_HOME"], !home.isEmpty { return URL(fileURLWithPath: home) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tcu")
    }

    static func makeDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    static func writeJSON<T: Encodable>(_ value: T, to url: URL) {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? e.encode(value) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

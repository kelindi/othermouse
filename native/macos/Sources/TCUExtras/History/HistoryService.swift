import Foundation
import TCUProtocol

private struct Stamp: Decodable { var timestamp: String }

/// Computer History recorder. Off until the user turns it on; state and settings persist in
/// `<root>/state.json` and `<root>/settings.json`. Events go to 10-minute segments:
/// `<root>/segments/<yyyy-mm-dd>/<segment-id>/{events.jsonl,metadata.json}`; suppressions to `<root>/suppressed.jsonl`.
@MainActor
public final class HistoryService {
    public static let shared = HistoryService(root: EventStreamFiles.tcuHome().appendingPathComponent("history"))
    public static let segmentLength: TimeInterval = 600

    struct PersistedState: Codable { var enabled = false; var pausedUntil: String?; var pausedIndefinitely = false; var startedAt: String? }
    struct SegmentMetadata: Codable {
        var segmentID: String
        var startedAt: String
        var endedAt: String?
        var eventCount: Int
        var firstEventAt: String?
        var lastEventAt: String?
    }
    final class Segment {
        let directory: URL
        var metadata: SegmentMetadata
        let events: JSONLWriter
        let start: Date
        init(directory: URL, metadata: SegmentMetadata, start: Date) {
            self.directory = directory; self.metadata = metadata; self.start = start
            events = JSONLWriter(directory.appendingPathComponent("events.jsonl"))
        }
        var metadataURL: URL { directory.appendingPathComponent("metadata.json") }
    }
    struct AppSession { var name: String; var bundleURL: String?; var startedAt: Date; var endedAt: Date?; var recorded = false; var domains: [String] = [] }

    public let root: URL
    var segmentsRoot: URL { root.appendingPathComponent("segments") }
    var memoriesRoot: URL { root.appendingPathComponent("memories") }
    var suppressedURL: URL { root.appendingPathComponent("suppressed.jsonl") }

    private(set) var state = PersistedState()
    private(set) var settings = ComputerUseIPCHistorySettings()
    private var pipeline: EventStreamPipeline!
    private var current: Segment?
    private let suppressed: JSONLWriter
    private var lastStoppedAt: Date?
    private(set) var recentApps: [String: AppSession] = [:]
    private var frontBundleID: String?
    /// Live source hookup; nil in tests, which call `ingest` directly.
    var source: LiveEventSource?
    private var subscription: UUID?
    private var pauseTimer: Task<Void, Never>?

    public init(root: URL, source: LiveEventSource? = nil) {
        self.root = root
        self.source = source
        suppressed = JSONLWriter(root.appendingPathComponent("suppressed.jsonl"))
        state = EventStreamFiles.readJSON(PersistedState.self, from: root.appendingPathComponent("state.json")) ?? PersistedState()
        settings = EventStreamFiles.readJSON(ComputerUseIPCHistorySettings.self, from: root.appendingPathComponent("settings.json"))
            ?? ComputerUseIPCHistorySettings()
        pipeline = EventStreamPipeline(settings: settings.observation,
                                       emit: { [unowned self] in self.write($0) },
                                       suppress: { [unowned self] in self.suppressed.append($0) })
    }

    // MARK: state machine

    public var currentState: ComputerUseIPCHistoryStatus.State {
        guard state.enabled else { return .stopped }
        if state.pausedIndefinitely { return .paused }
        if let until = state.pausedUntil.flatMap(EventStreamTime.date), until > Date() { return .paused }
        return .running
    }

    /// Called once at service start: picks up where the user left recording.
    public func restore() {
        if state.pausedUntil.flatMap(EventStreamTime.date).map({ $0 <= Date() }) == true { state.pausedUntil = nil; save() }
        apply()
    }

    @discardableResult public func start(now: Date = Date()) -> ComputerUseIPCHistoryStatus {
        if !state.enabled { state = PersistedState(enabled: true, startedAt: EventStreamTime.string(now)) }
        state.pausedUntil = nil; state.pausedIndefinitely = false
        save(); apply(now)
        return status()
    }

    @discardableResult public func stop(now: Date = Date()) -> ComputerUseIPCHistoryStatus {
        state = PersistedState()
        lastStoppedAt = now
        save(); apply(now)
        return status()
    }

    @discardableResult public func pause(_ duration: ComputerUseIPCHistoryPauseRequest.Duration?, now: Date = Date()) throws -> ComputerUseIPCHistoryStatus {
        guard state.enabled else { throw Self.off }
        switch duration {
        case nil: state.pausedIndefinitely = true; state.pausedUntil = nil
        case .thirtyMinutes?: state.pausedUntil = EventStreamTime.string(now.addingTimeInterval(1800))
        case .oneHour?: state.pausedUntil = EventStreamTime.string(now.addingTimeInterval(3600))
        case .untilTomorrow?:
            let tomorrow = Calendar.current.startOfDay(for: now.addingTimeInterval(86_400))
            state.pausedUntil = EventStreamTime.string(tomorrow)
        }
        save(); apply(now)
        return status()
    }

    @discardableResult public func resume(now: Date = Date()) throws -> ComputerUseIPCHistoryStatus {
        guard state.enabled else { throw Self.off }
        state.pausedUntil = nil; state.pausedIndefinitely = false
        save(); apply(now)
        return status()
    }

    static let off = ServiceError(.invalidRequest, "Computer History is off. The user can turn it on from the Other Mouse menu-bar item.")

    /// Starts or stops the live source and closes the open segment when not running.
    private func apply(_ now: Date = Date()) {
        pauseTimer?.cancel(); pauseTimer = nil
        if currentState == .running {
            if subscription == nil, let source {
                subscription = source.subscribe(tick: { [unowned self] in self.tick($0) }) { [unowned self] in self.ingest($0) }
            }
        } else {
            pipeline.flush()
            closeSegment(at: now)
            if let id = subscription { source?.unsubscribe(id); subscription = nil }
            if currentState == .paused, let until = state.pausedUntil.flatMap(EventStreamTime.date) {
                pauseTimer = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(1, until.timeIntervalSinceNow)))
                    guard !Task.isCancelled else { return }
                    self?.state.pausedUntil = nil
                    self?.save(); self?.apply()
                }
            }
        }
        ExtrasKeepAlive.update()
    }

    /// Service quit: close the open segment, keep the persisted state so recording resumes on next launch.
    public func shutdown(now: Date = Date()) {
        pipeline.flush()
        closeSegment(at: now)
    }

    private func save() {
        EventStreamFiles.makeDirectory(root)
        EventStreamFiles.writeJSON(state, to: root.appendingPathComponent("state.json"))
    }

    public func status() -> ComputerUseIPCHistoryStatus {
        ComputerUseIPCHistoryStatus(
            state: currentState, eventStreamRootPath: root.path,
            currentSegmentEventsPath: current?.events.url.path, currentSegmentMetadataPath: current?.metadataURL.path,
            suppressedEventsPath: suppressedURL.path,
            startedAt: state.startedAt.flatMap(EventStreamTime.date), endedAt: state.enabled ? nil : lastStoppedAt)
    }

    // MARK: settings

    public func updateSettings(_ new: ComputerUseIPCHistorySettings) -> ComputerUseIPCHistorySettings {
        settings = new
        pipeline.filter.settings = new.observation
        EventStreamFiles.makeDirectory(root)
        EventStreamFiles.writeJSON(settings, to: root.appendingPathComponent("settings.json"))
        return settings
    }

    public func updatePolicy(_ rule: ObservationRule, observe: Bool) -> ComputerUseIPCHistorySettings {
        var o = settings.observation
        let same: (ObservationRule) -> Bool = { $0.scope == rule.scope && $0.bundleID == rule.bundleID && $0.urlDomain?.lowercased() == rule.urlDomain?.lowercased() }
        o.allowlist.removeAll(where: same)
        o.blocklist.removeAll(where: same)
        if observe { o.allowlist.append(rule) } else { o.blocklist.append(rule) }
        return updateSettings(ComputerUseIPCHistorySettings(observation: o))
    }

    // MARK: recording

    public func ingest(_ o: Observation) {
        guard currentState == .running else { return }
        if case .appActivated = o.payload, let id = o.app?.bundleID {
            if let front = frontBundleID, front != id { recentApps[front]?.endedAt = o.time }
            frontBundleID = id
            var session = AppSession(name: o.app?.name ?? id, bundleURL: nil, startedAt: o.time)
            session.domains = recentApps[id]?.domains ?? []
            session.bundleURL = recentApps[id]?.bundleURL ?? source?.bundleURL(id)
            recentApps[id] = session
        }
        if let id = o.app?.bundleID, let host = ObservationFilter.host(of: o.window?.url), recentApps[id] != nil,
           pipeline.filter.suppression(for: o) != .privateBrowsingExcluded,
           !(recentApps[id]!.domains.contains(host)) {
            recentApps[id]!.domains.append(host)
        }
        if let current, o.time >= current.start.addingTimeInterval(Self.segmentLength) {
            pipeline.flush()
            closeSegment(at: current.start.addingTimeInterval(Self.segmentLength))
        }
        pipeline.ingest(o)
    }

    public func tick(_ now: Date) {
        pipeline.tick(now)
        if let current, now >= current.start.addingTimeInterval(Self.segmentLength) {
            pipeline.flush()
            closeSegment(at: current.start.addingTimeInterval(Self.segmentLength))
        }
    }

    private func write(_ r: EventRecord) {
        let time = EventStreamTime.date(r.timestamp) ?? Date()
        if current == nil { openSegment(at: time) }
        guard let segment = current else { return }
        segment.events.append(r)
        segment.metadata.eventCount += 1
        if segment.metadata.firstEventAt == nil { segment.metadata.firstEventAt = r.timestamp }
        segment.metadata.lastEventAt = r.timestamp
        if let id = r.app?.bundleID { recentApps[id]?.recorded = true }
        if segment.metadata.eventCount == 1 || segment.metadata.eventCount % 50 == 0 {
            EventStreamFiles.writeJSON(segment.metadata, to: segment.metadataURL)
        }
    }

    private func openSegment(at time: Date) {
        let id = EventStreamTime.stamp(time) + "-" + EventStreamTime.hex4()
        let day = String(id.prefix(10))
        let dir = segmentsRoot.appendingPathComponent(day).appendingPathComponent(id)
        EventStreamFiles.makeDirectory(dir)
        let segment = Segment(directory: dir, metadata: SegmentMetadata(segmentID: id, startedAt: EventStreamTime.string(time), eventCount: 0), start: time)
        EventStreamFiles.writeJSON(segment.metadata, to: segment.metadataURL)
        current = segment
    }

    private func closeSegment(at time: Date) {
        guard let segment = current else { return }
        current = nil
        segment.events.close()
        segment.metadata.endedAt = EventStreamTime.string(max(time, segment.start))
        EventStreamFiles.writeJSON(segment.metadata, to: segment.metadataURL)
    }

    // MARK: clearing

    public func clear(_ request: ComputerUseIPCHistoryClearRequest, now: Date = Date()) throws {
        let range: ClosedRange<Date>
        switch request.scope {
        case .all:
            pipeline.flush(); closeSegment(at: now)
            for url in [segmentsRoot, memoriesRoot, suppressedURL] { try? FileManager.default.removeItem(at: url) }
            for key in recentApps.keys { recentApps[key]?.recorded = false }
            return
        case .lastTenMinutes: range = now.addingTimeInterval(-600)...now
        case .lastHour: range = now.addingTimeInterval(-3600)...now
        case .lastDay: range = now.addingTimeInterval(-86_400)...now
        case .interval, .applicationSession:
            guard let i = request.interval, i.start <= i.end else {
                throw ServiceError(.invalidRequest, "Invalid ComputerUseIPCHistoryClearRequest: \(request.scope.rawValue) needs an interval with start <= end")
            }
            range = i.start...i.end
        }
        clear(range)
    }

    /// Removes events whose timestamp falls in `range` (and memories that overlap it). The open segment is
    /// closed first and a fresh one starts with the next event.
    func clear(_ range: ClosedRange<Date>) {
        // Event timestamps carry milliseconds; widen the bounds to whole milliseconds so edges match.
        let range = Date(timeIntervalSinceReferenceDate: (range.lowerBound.timeIntervalSinceReferenceDate * 1000).rounded(.down) / 1000)
            ... Date(timeIntervalSinceReferenceDate: (range.upperBound.timeIntervalSinceReferenceDate * 1000).rounded(.up) / 1000)
        pipeline.flush()
        if let current { closeSegment(at: min(Date(), current.start.addingTimeInterval(Self.segmentLength))) }
        let fm = FileManager.default
        for dir in segmentDirectories() {
            let metaURL = dir.appendingPathComponent("metadata.json")
            guard var meta = EventStreamFiles.readJSON(SegmentMetadata.self, from: metaURL),
                  let first = meta.firstEventAt.flatMap(EventStreamTime.date),
                  let last = meta.lastEventAt.flatMap(EventStreamTime.date),
                  first <= range.upperBound, last >= range.lowerBound else { continue }
            let eventsURL = dir.appendingPathComponent("events.jsonl")
            let lines = ((try? String(contentsOf: eventsURL, encoding: .utf8)) ?? "").split(separator: "\n")
            var kept: [Substring] = []
            for line in lines {
                let t = (try? JSONDecoder().decode(Stamp.self, from: Data(line.utf8))).flatMap { EventStreamTime.date($0.timestamp) }
                if let t, range.contains(t) { continue }
                kept.append(line)
            }
            if kept.isEmpty { try? fm.removeItem(at: dir); continue }
            try? (kept.joined(separator: "\n") + "\n").write(to: eventsURL, atomically: true, encoding: .utf8)
            let stamps = kept.compactMap { try? JSONDecoder().decode(Stamp.self, from: Data($0.utf8)).timestamp }
            meta.eventCount = kept.count
            meta.firstEventAt = stamps.first
            meta.lastEventAt = stamps.last
            EventStreamFiles.writeJSON(meta, to: metaURL)
        }
        for url in (try? fm.contentsOfDirectory(at: memoriesRoot, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "md" {
            guard let window = Self.memoryWindow(url), window.lowerBound <= range.upperBound, window.upperBound >= range.lowerBound else { continue }
            try? fm.removeItem(at: url)
        }
    }

    func segmentDirectories() -> [URL] {
        let fm = FileManager.default
        let days = (try? fm.contentsOfDirectory(at: segmentsRoot, includingPropertiesForKeys: nil)) ?? []
        return days.flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("metadata.json").path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// `start:`/`end:` from a memory file's YAML frontmatter (written by packages/cua/src/extras/history).
    static func memoryWindow(_ url: URL) -> ClosedRange<Date>? {
        guard let text = try? String(contentsOf: url, encoding: .utf8), text.hasPrefix("---") else { return nil }
        var start: Date?, end: Date?
        for line in text.split(separator: "\n").dropFirst().prefix(40) {
            if line == "---" { break }
            let value = line.split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
            if line.hasPrefix("start:") { start = value.flatMap(EventStreamTime.date) }
            if line.hasPrefix("end:") { end = value.flatMap(EventStreamTime.date) }
        }
        guard let start, let end, start <= end else { return nil }
        return start...end
    }

    /// Whether any recorded event is newer than `now - seconds`.
    func hasEvents(since date: Date) -> Bool {
        if let current, current.metadata.eventCount > 0,
           current.metadata.lastEventAt.flatMap(EventStreamTime.date).map({ $0 >= date }) == true { return true }
        let fm = FileManager.default
        let dayCutoff = String(EventStreamTime.stamp(date).prefix(10))
        let days = ((try? fm.contentsOfDirectory(at: segmentsRoot, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent >= dayCutoff }
        for day in days {
            for dir in (try? fm.contentsOfDirectory(at: day, includingPropertiesForKeys: nil)) ?? [] {
                if let last = EventStreamFiles.readJSON(SegmentMetadata.self, from: dir.appendingPathComponent("metadata.json"))?
                    .lastEventAt.flatMap(EventStreamTime.date), last >= date { return true }
            }
        }
        return false
    }
}

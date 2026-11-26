import Foundation
import TCUProtocol

// Record & Replay: a recording of up to 30 minutes (the user stops or discards it from floating controls), written to
// `~/.tcu/recordings/<sessionID>/{events.jsonl,metadata.json,suppressed.jsonl}` with the same recorder core
// and exclusions as Computer History.

public enum EventStreamEndReason: String, Codable, Sendable {
    case toolStopped = "tool_stopped", debugUIStopped = "debug_ui_stopped"
    case recordingControlsStopped = "recording_controls_stopped", recordingControlsCancelled = "recording_controls_cancelled"
    case maxDuration = "max_duration", serviceTerminated = "service_terminated"
}

public struct ComputerUseIPCEventStreamSessionStatus: Codable, Sendable, Equatable {
    public var isRecording: Bool
    public var sessionID: String?
    public var sessionDirectoryPath: String?
    public var eventsPath: String?
    public var metadataPath: String?
    public var suppressedEventsPath: String?
    public var startedAt: Date?
    public var endedAt: Date?
    public var endReason: EventStreamEndReason?
    public var maxDurationSeconds: Int
}

public struct ComputerUseIPCEventStreamStartRequest: TCURequest { public typealias Response = ComputerUseIPCEventStreamSessionStatus; public init() {} }
public struct ComputerUseIPCEventStreamStatusRequest: TCURequest { public typealias Response = ComputerUseIPCEventStreamSessionStatus; public init() {} }
public struct ComputerUseIPCEventStreamStopRequest: TCURequest {
    public typealias Response = ComputerUseIPCEventStreamSessionStatus
    public var reason: EventStreamEndReason
    public init(reason: EventStreamEndReason) { self.reason = reason }
}

@MainActor
public final class RecordReplayService {
    public static let shared = RecordReplayService(root: EventStreamFiles.tcuHome().appendingPathComponent("recordings"),
                                                   source: LiveEventSource.shared, controls: RecordingControls())
    public static let maxDurationSeconds = 1800

    struct Metadata: Codable {
        var sessionID: String
        var startedAt: String
        var endedAt: String?
        var endReason: EventStreamEndReason?
        var eventCount: Int
        var maxDurationSeconds: Int
    }
    final class Session {
        let directory: URL
        var metadata: Metadata
        let events: JSONLWriter
        let suppressed: JSONLWriter
        var pipeline: EventStreamPipeline!
        var subscription: UUID?
        var limit: Task<Void, Never>?
        init(directory: URL, metadata: Metadata) {
            self.directory = directory; self.metadata = metadata
            events = JSONLWriter(directory.appendingPathComponent("events.jsonl"))
            suppressed = JSONLWriter(directory.appendingPathComponent("suppressed.jsonl"))
        }
    }

    let root: URL
    let source: LiveEventSource?
    let controls: RecordingControls?
    /// Exclusion settings (Computer History's, so one blocklist covers both).
    var settings: () -> ObservationSettings = { HistoryService.shared.settings.observation }
    private var session: Session?
    private var last = ComputerUseIPCEventStreamSessionStatus(isRecording: false, maxDurationSeconds: RecordReplayService.maxDurationSeconds)
    var maxDuration = TimeInterval(RecordReplayService.maxDurationSeconds)

    public init(root: URL, source: LiveEventSource?, controls: RecordingControls?) {
        self.root = root; self.source = source; self.controls = controls
    }

    public func status() -> ComputerUseIPCEventStreamSessionStatus {
        guard let s = session else { return last }
        return Self.status(s, recording: true)
    }

    @discardableResult public func start(now: Date = Date()) -> ComputerUseIPCEventStreamSessionStatus {
        if session != nil { return status() }
        let id = EventStreamTime.stamp(now) + "-" + EventStreamTime.hex4()
        let dir = root.appendingPathComponent(id)
        EventStreamFiles.makeDirectory(dir)
        let s = Session(directory: dir, metadata: Metadata(sessionID: id, startedAt: EventStreamTime.string(now), eventCount: 0,
                                                            maxDurationSeconds: Self.maxDurationSeconds))
        s.pipeline = EventStreamPipeline(settings: settings(), emit: { [unowned s] r in
            s.events.append(r); s.metadata.eventCount += 1
        }, suppress: { [unowned s] in s.suppressed.append($0) })
        EventStreamFiles.writeJSON(s.metadata, to: dir.appendingPathComponent("metadata.json"))
        s.subscription = source?.subscribe(tick: { [unowned s] in s.pipeline.tick($0) }) { [unowned s] in s.pipeline.ingest($0) }
        let limit = maxDuration
        s.limit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            guard !Task.isCancelled else { return }
            self?.stop(.maxDuration)
        }
        session = s
        controls?.show(startedAt: now)
        ExtrasKeepAlive.update()
        return status()
    }

    /// Feeds a synthetic observation to the open session (tests; the live source calls the pipeline directly).
    func ingest(_ o: Observation) { session?.pipeline.ingest(o) }

    @discardableResult public func stop(_ reason: EventStreamEndReason, now: Date = Date()) -> ComputerUseIPCEventStreamSessionStatus {
        guard let s = session else { return last }
        session = nil
        s.limit?.cancel()
        if let id = s.subscription { source?.unsubscribe(id) }
        s.pipeline.flush()
        s.events.close(); s.suppressed.close()
        s.metadata.endedAt = EventStreamTime.string(now)
        s.metadata.endReason = reason
        controls?.hide()
        ExtrasKeepAlive.update()
        if reason == .recordingControlsCancelled {
            try? FileManager.default.removeItem(at: s.directory)
            last = ComputerUseIPCEventStreamSessionStatus(isRecording: false, sessionID: s.metadata.sessionID,
                                                         startedAt: EventStreamTime.date(s.metadata.startedAt), endedAt: now,
                                                         endReason: reason, maxDurationSeconds: Self.maxDurationSeconds)
        } else {
            EventStreamFiles.writeJSON(s.metadata, to: s.directory.appendingPathComponent("metadata.json"))
            last = Self.status(s, recording: false)
            controls?.saved(take: Self.takeCount(in: root))
        }
        return last
    }

    /// Saved recordings so far (folders under `root`), for the "Take 03 saved" pill.
    static func takeCount(in root: URL) -> Int {
        let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }.count
    }

    private static func status(_ s: Session, recording: Bool) -> ComputerUseIPCEventStreamSessionStatus {
        ComputerUseIPCEventStreamSessionStatus(
            isRecording: recording, sessionID: s.metadata.sessionID, sessionDirectoryPath: s.directory.path,
            eventsPath: s.events.url.path, metadataPath: s.directory.appendingPathComponent("metadata.json").path,
            suppressedEventsPath: s.suppressed.url.path, startedAt: EventStreamTime.date(s.metadata.startedAt),
            endedAt: s.metadata.endedAt.flatMap(EventStreamTime.date), endReason: s.metadata.endReason,
            maxDurationSeconds: maxDurationSeconds)
    }
}

import Foundation
import TCUProtocol

// Computer History and status-item wire types. Dates on the wire are
// seconds since 2001; dates inside recorder files are ISO-8601 strings.

public struct ComputerUseIPCHistoryStatus: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable { case stopped, running, paused }
    public var state: State
    public var eventStreamRootPath: String?
    public var currentSegmentEventsPath: String?
    public var currentSegmentMetadataPath: String?
    public var suppressedEventsPath: String?
    public var startedAt: Date?
    public var endedAt: Date?
    public init(state: State, eventStreamRootPath: String? = nil, currentSegmentEventsPath: String? = nil,
                currentSegmentMetadataPath: String? = nil, suppressedEventsPath: String? = nil,
                startedAt: Date? = nil, endedAt: Date? = nil) {
        self.state = state; self.eventStreamRootPath = eventStreamRootPath
        self.currentSegmentEventsPath = currentSegmentEventsPath; self.currentSegmentMetadataPath = currentSegmentMetadataPath
        self.suppressedEventsPath = suppressedEventsPath; self.startedAt = startedAt; self.endedAt = endedAt
    }
}

public struct ObservationRule: Codable, Sendable, Equatable, Hashable {
    public enum Scope: String, Codable, Sendable { case app, url }
    public var scope: Scope
    public var bundleID: String?
    public var urlDomain: String?
    public init(scope: Scope, bundleID: String? = nil, urlDomain: String? = nil) {
        self.scope = scope; self.bundleID = bundleID; self.urlDomain = urlDomain
    }
}

public struct ObservationSettings: Codable, Sendable, Equatable {
    public enum Behavior: String, Codable, Sendable { case observe, doNotObserve = "do_not_observe" }
    public var defaultApplicationBehavior: Behavior
    public var defaultURLBehavior: Behavior
    public var allowlist: [ObservationRule]
    public var blocklist: [ObservationRule]
    public init(defaultApplicationBehavior: Behavior = .observe, defaultURLBehavior: Behavior = .observe,
                allowlist: [ObservationRule] = [], blocklist: [ObservationRule] = []) {
        self.defaultApplicationBehavior = defaultApplicationBehavior; self.defaultURLBehavior = defaultURLBehavior
        self.allowlist = allowlist; self.blocklist = blocklist
    }
}

public struct ComputerUseIPCHistorySettings: Codable, Sendable, Equatable {
    public var observation: ObservationSettings
    public init(observation: ObservationSettings = ObservationSettings()) { self.observation = observation }
}

// Start/Stop/Status/Pause/Resume answer the status; settings requests answer the
// settings; ClearHistory answers `{}`.
public struct ComputerUseIPCHistoryStartRequest: TCURequest { public typealias Response = ComputerUseIPCHistoryStatus; public init() {} }
public struct ComputerUseIPCHistoryStopRequest: TCURequest { public typealias Response = ComputerUseIPCHistoryStatus; public init() {} }
public struct ComputerUseIPCHistoryStatusRequest: TCURequest { public typealias Response = ComputerUseIPCHistoryStatus; public init() {} }
public struct ComputerUseIPCHistoryResumeRequest: TCURequest { public typealias Response = ComputerUseIPCHistoryStatus; public init() {} }
public struct ComputerUseIPCHistoryGetSettingsRequest: TCURequest { public typealias Response = ComputerUseIPCHistorySettings; public init() {} }

public struct ComputerUseIPCHistoryPauseRequest: TCURequest {
    public typealias Response = ComputerUseIPCHistoryStatus
    public enum Duration: String, Codable, Sendable {
        case thirtyMinutes = "thirty_minutes", oneHour = "one_hour", untilTomorrow = "until_tomorrow"
    }
    public var duration: Duration?
    public init(duration: Duration? = nil) { self.duration = duration }
}

public struct ComputerUseIPCHistoryUpdateSettingsRequest: TCURequest {
    public typealias Response = ComputerUseIPCHistorySettings
    public var settings: ComputerUseIPCHistorySettings
    public init(settings: ComputerUseIPCHistorySettings) { self.settings = settings }
}

public struct ComputerUseIPCHistoryUpdateObservationPolicyRequest: TCURequest {
    public typealias Response = ComputerUseIPCHistorySettings
    public var target: ObservationRule
    public var observe: Bool
    public init(target: ObservationRule, observe: Bool) { self.target = target; self.observe = observe }
}

public struct ComputerUseIPCHistoryClearRequest: TCURequest {
    public typealias Response = ComputerUseIPCEmptyResponse
    public enum Scope: String, Codable, Sendable {
        case applicationSession = "application_session", lastTenMinutes = "last_ten_minutes", lastHour = "last_hour"
        case lastDay = "last_day", all, interval
    }
    public struct Interval: Codable, Sendable, Equatable {
        public var start: Date
        public var end: Date
        public init(start: Date, end: Date) { self.start = start; self.end = end }
    }
    public var scope: Scope
    public var interval: Interval?
    public init(scope: Scope, interval: Interval? = nil) { self.scope = scope; self.interval = interval }
}

// MARK: Status item

public struct ComputerUseIPCStatusItemMenuStateRequest: TCURequest {
    public typealias Response = ComputerUseIPCStatusItemMenuState
    public init() {}
}

public struct ComputerUseIPCStatusItemMenuState: Codable, Sendable, Equatable {
    public struct Application: Codable, Sendable, Equatable {
        public var id: String
        public var name: String
        public var bundleIdentifier: String?
        public var bundleURL: String?
    }
    public struct ComputerUse: Codable, Sendable, Equatable {
        public var activeApplications: [Application]
    }
    public struct HistoryAvailability: Codable, Sendable, Equatable {
        public var lastTenMinutes: Bool
        public var lastHour: Bool
        public var lastDay: Bool
    }
    public struct ApplicationSession: Codable, Sendable, Equatable {
        public var startedAt: String
        public var endedAt: String?
        public var canClearHistory: Bool
    }
    public struct RecentDomain: Codable, Sendable, Equatable {
        public var domain: String
        public var isExcluded: Bool
    }
    public struct RecentApplication: Codable, Sendable, Equatable {
        public var id: String
        public var name: String
        public var bundleIdentifier: String?
        public var bundleURL: String?
        public var isExcluded: Bool
        public var lastSession: ApplicationSession
        public var domains: [RecentDomain]
    }
    public struct ComputerHistory: Codable, Sendable, Equatable {
        public var state: ComputerUseIPCHistoryStatus.State
        public var canClearHistory: HistoryAvailability
        public var recentApplications: [RecentApplication]
    }
    public var computerUse: ComputerUse
    public var computerHistory: ComputerHistory
}

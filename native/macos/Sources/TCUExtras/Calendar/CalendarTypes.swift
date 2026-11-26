import Foundation
import TCUProtocol

// Calendar wire types.

public struct ComputerUseIPCCalendarSource: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
}

public struct ComputerUseIPCCalendar: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var source: ComputerUseIPCCalendarSource
    public var allowsContentModifications: Bool
    public var isDefault: Bool
}

/// A recurring event's occurrence is addressed by its identifier plus its dates.
public struct ComputerUseIPCCalendarEventID: Codable, Sendable, Equatable {
    public var identifier: String
    public var startDate: Date
    public var endDate: Date
}

public struct ComputerUseIPCCalendarAttendee: Codable, Sendable, Equatable {
    public var email: String?
    public var name: String?
    public var isCurrentUser: Bool?
}

public enum ComputerUseIPCCalendarParticipantStatus: String, Codable, Sendable {
    case unknown, pending, accepted, declined, tentative, delegated, completed
    case inProcess = "in_process"
}

public struct ComputerUseIPCCalendarEvent: Codable, Sendable, Equatable {
    public var id: ComputerUseIPCCalendarEventID
    public var calendarID: String
    public var title: String
    public var startDate: Date
    public var endDate: Date
    public var isAllDay: Bool
    public var location: String?
    public var notes: String?
    public var url: String?
    public var attendees: [ComputerUseIPCCalendarAttendee]
    public var recurrenceRFC2445: String?
    public var isCanceled: Bool
    public var currentUserParticipantStatus: ComputerUseIPCCalendarParticipantStatus
    public var isEditable: Bool
}

public struct ComputerUseIPCCalendarEventsPage: Codable, Sendable, Equatable {
    public var events: [ComputerUseIPCCalendarEvent]
    public var nextCursor: String?
}

public enum ComputerUseIPCCalendarSpan: String, Codable, Sendable {
    case thisEvent = "this_event", futureEvents = "future_events"
}

public struct ComputerUseIPCCalendarListCalendarsRequest: TCURequest {
    public typealias Response = [ComputerUseIPCCalendar]
}

public struct ComputerUseIPCCalendarListEventsRequest: TCURequest {
    public typealias Response = ComputerUseIPCCalendarEventsPage
    public var startDate: Date
    public var endDate: Date
    public var calendarIDs: [String]
    public var limit: Int
    public var cursor: String?
}

public struct ComputerUseIPCCalendarGetEventRequest: TCURequest {
    public typealias Response = ComputerUseIPCCalendarEvent
    public var id: ComputerUseIPCCalendarEventID
}

public struct ComputerUseIPCCalendarCreateEventRequest: TCURequest {
    public typealias Response = ComputerUseIPCCalendarEvent
    public var calendarID: String?
    public var title: String
    public var startDate: Date
    public var endDate: Date?
    public var isAllDay: Bool
    public var location: String?
    public var notes: String?
    public var url: String?
    public var recurrenceRFC2445: String?
    public var attendees: [ComputerUseIPCCalendarAttendee]?
}

public struct ComputerUseIPCCalendarUpdateEventRequest: TCURequest {
    public typealias Response = ComputerUseIPCCalendarEvent
    public var id: ComputerUseIPCCalendarEventID
    public var calendarID: String?
    public var title: String?
    public var startDate: Date?
    public var endDate: Date?
    public var isAllDay: Bool?
    public var location: String?
    public var notes: String?
    public var url: String?
    public var recurrenceRFC2445: String?
    public var attendees: [ComputerUseIPCCalendarAttendee]?
    public var span: ComputerUseIPCCalendarSpan
}

public struct ComputerUseIPCCalendarDeleteEventRequest: TCURequest {
    public typealias Response = ComputerUseIPCEmptyResponse
    public var id: ComputerUseIPCCalendarEventID
    public var span: ComputerUseIPCCalendarSpan
}

enum CalendarError {
    static let pending = ServiceError(.calendarPermissionsPending, "Waiting for Calendar permission; call this tool again.")
    static let denied = ServiceError(.calendarPermissionsDenied, "Calendar access was denied.")
    static let range = ServiceError(.calendarInvalidRequest, "The date range must be 31 days or less.")
    static func invalid(_ message: String) -> ServiceError { ServiceError(.calendarInvalidRequest, message) }
}

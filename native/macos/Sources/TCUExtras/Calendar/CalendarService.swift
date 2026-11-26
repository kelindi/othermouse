import EventKit
import Foundation
import TCUProtocol

/// EventKit-backed calendar CRUD.
actor CalendarService {
    private var cachedStore: EKEventStore?

    /// Full access or nothing; asking for access starts the system prompt and returns `pending` meanwhile.
    private func store() throws -> EKEventStore {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            if let s = cachedStore { return s }
            let s = EKEventStore()
            cachedStore = s
            return s
        case .notDetermined:
            EKEventStore().requestFullAccessToEvents { _, _ in }
            throw CalendarError.pending
        default:
            throw CalendarError.denied
        }
    }

    static func validateRange(_ start: Date, _ end: Date, calendar: Calendar = .current) throws {
        guard end > start else { throw CalendarError.invalid("endDate must be after startDate.") }
        guard let max = calendar.date(byAdding: .day, value: 31, to: start), end <= max else { throw CalendarError.range }
    }

    /// Offset cursor over a stable order (start date, then identifier).
    static func page<T>(_ items: [T], limit: Int, cursor: String?) throws -> (ArraySlice<T>, String?) {
        guard (1 ... 500).contains(limit) else { throw CalendarError.invalid("limit must be between 1 and 500.") }
        let offset = try cursor.map { c -> Int in
            guard let n = Int(c), n >= 0 else { throw CalendarError.invalid("Invalid cursor.") }
            return n
        } ?? 0
        let slice = items.dropFirst(offset).prefix(limit)
        return (slice, offset + slice.count < items.count ? String(offset + slice.count) : nil)
    }

    func listCalendars() throws -> [ComputerUseIPCCalendar] {
        let s = try store()
        let defaultID = s.defaultCalendarForNewEvents?.calendarIdentifier
        return s.calendars(for: .event).map {
            ComputerUseIPCCalendar(id: $0.calendarIdentifier, title: $0.title,
                                   source: ComputerUseIPCCalendarSource(id: $0.source?.sourceIdentifier ?? "", title: $0.source?.title ?? ""),
                                   allowsContentModifications: $0.allowsContentModifications, isDefault: $0.calendarIdentifier == defaultID)
        }
    }

    private static func calendar(_ id: String, in s: EKEventStore) throws -> EKCalendar {
        guard let c = s.calendar(withIdentifier: id) else { throw CalendarError.invalid("No calendar has id '\(id)'.") }
        return c
    }

    func listEvents(_ r: ComputerUseIPCCalendarListEventsRequest) throws -> ComputerUseIPCCalendarEventsPage {
        try Self.validateRange(r.startDate, r.endDate)
        let s = try store()
        let calendars = try r.calendarIDs.isEmpty ? nil : r.calendarIDs.map { try Self.calendar($0, in: s) }
        let events = s.events(matching: s.predicateForEvents(withStart: r.startDate, end: r.endDate, calendars: calendars))
            .map(Self.wire)
            .sorted { ($0.startDate, $0.id.identifier) < ($1.startDate, $1.id.identifier) }
        let (slice, next) = try Self.page(events, limit: r.limit, cursor: r.cursor)
        return ComputerUseIPCCalendarEventsPage(events: Array(slice), nextCursor: next)
    }

    /// Finds one occurrence: same identifier and the same start date (to the second).
    private func find(_ id: ComputerUseIPCCalendarEventID, in s: EKEventStore) throws -> EKEvent {
        let window = s.predicateForEvents(withStart: id.startDate.addingTimeInterval(-1), end: id.endDate.addingTimeInterval(1), calendars: nil)
        if let e = s.events(matching: window).first(where: {
            $0.eventIdentifier == id.identifier && abs($0.startDate.timeIntervalSince(id.startDate)) < 1
        }) { return e }
        if let e = s.event(withIdentifier: id.identifier), !e.hasRecurrenceRules { return e }
        throw CalendarError.invalid("No event matches that id; list events again to get a current id.")
    }

    func getEvent(_ r: ComputerUseIPCCalendarGetEventRequest) throws -> ComputerUseIPCCalendarEvent {
        let s = try store()
        return Self.wire(try find(r.id, in: s))
    }

    private static let noAttendees = "Calendar cannot invite attendees from Other Mouse; leave attendees out."

    func createEvent(_ r: ComputerUseIPCCalendarCreateEventRequest) throws -> ComputerUseIPCCalendarEvent {
        let s = try store()
        guard r.attendees?.isEmpty ?? true else { throw CalendarError.invalid(Self.noAttendees) }
        guard !r.title.trimmingCharacters(in: .whitespaces).isEmpty else { throw CalendarError.invalid("title must not be empty.") }
        let e = EKEvent(eventStore: s)
        guard let cal = try r.calendarID.map({ try Self.calendar($0, in: s) }) ?? s.defaultCalendarForNewEvents else {
            throw CalendarError.invalid("There is no default calendar; pass calendar_id.")
        }
        e.calendar = cal
        e.title = r.title
        e.isAllDay = r.isAllDay
        e.startDate = r.startDate
        e.endDate = r.endDate ?? r.startDate.addingTimeInterval(r.isAllDay ? 0 : 3600)
        e.location = r.location
        e.notes = r.notes
        e.url = r.url.flatMap(URL.init(string:))
        if let rule = r.recurrenceRFC2445, !rule.isEmpty { e.recurrenceRules = [try RRule.parse(rule)] }
        try save(e, span: .thisEvent, in: s)
        return Self.wire(e)
    }

    func updateEvent(_ r: ComputerUseIPCCalendarUpdateEventRequest) throws -> ComputerUseIPCCalendarEvent {
        let s = try store()
        guard r.attendees == nil else { throw CalendarError.invalid(Self.noAttendees) }
        let e = try find(r.id, in: s)
        if let id = r.calendarID { e.calendar = try Self.calendar(id, in: s) }
        if let v = r.title { e.title = v }
        if let v = r.isAllDay { e.isAllDay = v }
        if let v = r.startDate { e.startDate = v }
        if let v = r.endDate { e.endDate = v }
        if let v = r.location { e.location = v.isEmpty ? nil : v }
        if let v = r.notes { e.notes = v.isEmpty ? nil : v }
        if let v = r.url { e.url = v.isEmpty ? nil : URL(string: v) }
        if let v = r.recurrenceRFC2445 { e.recurrenceRules = v.isEmpty ? nil : [try RRule.parse(v)] }
        try save(e, span: r.span == .futureEvents ? .futureEvents : .thisEvent, in: s)
        return Self.wire(e)
    }

    func deleteEvent(_ r: ComputerUseIPCCalendarDeleteEventRequest) throws -> ComputerUseIPCEmptyResponse {
        let s = try store()
        let e = try find(r.id, in: s)
        guard e.calendar.allowsContentModifications else { throw CalendarError.invalid("The calendar '\(e.calendar.title)' is read-only.") }
        do { try s.remove(e, span: r.span == .futureEvents ? .futureEvents : .thisEvent, commit: true) } catch {
            throw CalendarError.invalid("Calendar could not delete the event: \(error.localizedDescription)")
        }
        return ComputerUseIPCEmptyResponse()
    }

    private func save(_ e: EKEvent, span: EKSpan, in s: EKEventStore) throws {
        guard e.calendar.allowsContentModifications else { throw CalendarError.invalid("The calendar '\(e.calendar.title)' is read-only.") }
        guard e.endDate >= e.startDate else { throw CalendarError.invalid("endDate must not be before startDate.") }
        do { try s.save(e, span: span, commit: true) } catch {
            s.reset()
            throw CalendarError.invalid("Calendar could not save the event: \(error.localizedDescription)")
        }
    }

    static func wire(_ e: EKEvent) -> ComputerUseIPCCalendarEvent {
        let attendees = (e.attendees ?? []).map { p in
            ComputerUseIPCCalendarAttendee(
                email: p.url.scheme?.lowercased() == "mailto" ? String(p.url.absoluteString.dropFirst("mailto:".count)) : nil,
                name: p.name, isCurrentUser: p.isCurrentUser ? true : nil)
        }
        return ComputerUseIPCCalendarEvent(
            id: ComputerUseIPCCalendarEventID(identifier: e.eventIdentifier ?? e.calendarItemIdentifier, startDate: e.startDate, endDate: e.endDate),
            calendarID: e.calendar?.calendarIdentifier ?? "", title: e.title ?? "", startDate: e.startDate, endDate: e.endDate,
            isAllDay: e.isAllDay, location: e.location.flatMap { $0.isEmpty ? nil : $0 }, notes: e.notes.flatMap { $0.isEmpty ? nil : $0 },
            url: e.url?.absoluteString, attendees: attendees, recurrenceRFC2445: e.recurrenceRules?.first.map(RRule.format),
            isCanceled: e.status == .canceled,
            currentUserParticipantStatus: (e.attendees?.first { $0.isCurrentUser }).map { status($0.participantStatus) } ?? .unknown,
            isEditable: e.calendar?.allowsContentModifications ?? false)
    }

    static func status(_ s: EKParticipantStatus) -> ComputerUseIPCCalendarParticipantStatus {
        switch s {
        case .pending: .pending
        case .accepted: .accepted
        case .declined: .declined
        case .tentative: .tentative
        case .delegated: .delegated
        case .completed: .completed
        case .inProcess: .inProcess
        default: .unknown
        }
    }
}

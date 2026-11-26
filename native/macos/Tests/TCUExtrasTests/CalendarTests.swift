import EventKit
import Foundation
import TCUProtocol
import Testing
@testable import TCUExtras

private let ipcDir = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("testdata/ipc")

private func roundTrips<T: Codable>(_ type: T.Type, _ value: Any) throws -> Bool {
    let decoded = try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: value))
    let again = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded))
    return NSDictionary(dictionary: ["v": again]).isEqual(to: ["v": value])
}

private func check<R: TCURequest>(_ type: R.Type) throws {
    let file = ipcDir.appendingPathComponent("\(R.typeName).json")
    let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    #expect(try roundTrips(R.self, fixture["request"]!), "request \(R.typeName)")
    #expect(try roundTrips(R.Response.self, fixture["response"]!), "response \(R.typeName)")
}

@Test func messagesAndCalendarFixturesRoundTrip() throws {
    try check(ComputerUseIPCMessagesFindChatsRequest.self)
    try check(ComputerUseIPCMessagesSearchChatsRequest.self)
    try check(ComputerUseIPCMessagesReadMessagesRequest.self)
    try check(ComputerUseIPCMessagesSearchMessagesRequest.self)
    try check(ComputerUseIPCMessagesPrepareSendRequest.self)
    try check(ComputerUseIPCMessagesCommitSendRequest.self)
    try check(ComputerUseIPCMessagesCountActivityRequest.self)
    try check(ComputerUseIPCMessagesReadImageRequest.self)
    try check(TCUContactsSearchRequest.self)
    try check(ComputerUseIPCCalendarListCalendarsRequest.self)
    try check(ComputerUseIPCCalendarListEventsRequest.self)
    try check(ComputerUseIPCCalendarGetEventRequest.self)
    try check(ComputerUseIPCCalendarCreateEventRequest.self)
    try check(ComputerUseIPCCalendarUpdateEventRequest.self)
    try check(ComputerUseIPCCalendarDeleteEventRequest.self)
}

@Test func rruleRoundTrips() throws {
    for rule in ["FREQ=DAILY", "FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,WE;COUNT=5", "FREQ=MONTHLY;BYDAY=-1FR;UNTIL=20271231T000000Z",
                 "FREQ=YEARLY;BYMONTH=3;BYMONTHDAY=14", "FREQ=MONTHLY;BYDAY=MO,TU,WE,TH,FR;BYSETPOS=-1"] {
        let out = RRule.format(try RRule.parse(rule))
        #expect(out == rule)
    }
    #expect(RRule.format(try RRule.parse("RRULE:freq=weekly;until=20271231")) .hasPrefix("FREQ=WEEKLY;UNTIL=2027"))
    for bad in ["", "FREQ=HOURLY", "FREQ=DAILY;COUNT=0", "FREQ=WEEKLY;BYDAY=XX", "FREQ=DAILY;INTERVAL=0", "FREQ"] {
        #expect(throws: ServiceError.self) { try RRule.parse(bad) }
    }
}

@Test func listRangeIsAtMost31Days() throws {
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!
    let start = Date(timeIntervalSinceReferenceDate: 815_702_400)
    try CalendarService.validateRange(start, start.addingTimeInterval(31 * 86_400), calendar: utc)
    do {
        try CalendarService.validateRange(start, start.addingTimeInterval(31 * 86_400 + 1), calendar: utc)
        Issue.record("expected a range error")
    } catch let e as ServiceError {
        #expect(e.code == .calendarInvalidRequest && e.message == "The date range must be 31 days or less.")
    }
    #expect(throws: ServiceError.self) { try CalendarService.validateRange(start, start, calendar: utc) }
}

@Test func eventPagesUseOffsetCursors() throws {
    let items = Array(0 ..< 7)
    let (a, c1) = try CalendarService.page(items, limit: 3, cursor: nil)
    #expect(Array(a) == [0, 1, 2] && c1 == "3")
    let (b, c2) = try CalendarService.page(items, limit: 3, cursor: c1)
    #expect(Array(b) == [3, 4, 5] && c2 == "6")
    let (c, c3) = try CalendarService.page(items, limit: 3, cursor: c2)
    #expect(Array(c) == [6] && c3 == nil)
    #expect(throws: ServiceError.self) { try CalendarService.page(items, limit: 0, cursor: nil) }
    #expect(throws: ServiceError.self) { try CalendarService.page(items, limit: 3, cursor: "-1") }
}

@Test func participantStatusWireNames() throws {
    #expect(CalendarService.status(.inProcess).rawValue == "in_process")
    #expect(CalendarService.status(.accepted) == .accepted)
    #expect(CalendarService.status(.unknown) == .unknown)
    #expect(ComputerUseIPCCalendarSpan.futureEvents.rawValue == "future_events")
}

/// Opt-in live CRUD on a calendar the tester created for this purpose (never a real one):
/// `TCU_LIVE_CALENDAR_ID=<calendar id> swift test --filter TCUExtrasTests.liveCalendarCRUD`. Needs full Calendar
/// access for the test runner; deletes everything it creates.
@Test(.enabled(if: ProcessInfo.processInfo.environment["TCU_LIVE_CALENDAR_ID"] != nil))
func liveCalendarCRUD() async throws {
    let calendarID = ProcessInfo.processInfo.environment["TCU_LIVE_CALENDAR_ID"]!
    let s = CalendarService()
    #expect(try await s.listCalendars().contains { $0.id == calendarID })
    let start = Calendar.current.date(byAdding: .day, value: 2, to: Calendar.current.startOfDay(for: Date()))!.addingTimeInterval(9 * 3600)
    let created = try await s.createEvent(ComputerUseIPCCalendarCreateEventRequest(
        calendarID: calendarID, title: "tcu live test", startDate: start, endDate: start.addingTimeInterval(1800), isAllDay: false,
        recurrenceRFC2445: "FREQ=DAILY;COUNT=3"))
    #expect(created.recurrenceRFC2445 == "FREQ=DAILY;COUNT=3")
    let page = try await s.listEvents(ComputerUseIPCCalendarListEventsRequest(startDate: start, endDate: start.addingTimeInterval(3 * 86_400),
                                                                              calendarIDs: [calendarID], limit: 10))
    let occurrences = page.events.filter { $0.id.identifier == created.id.identifier }
    #expect(occurrences.count == 3)
    let second = try #require(occurrences.dropFirst().first)
    let updated = try await s.updateEvent(ComputerUseIPCCalendarUpdateEventRequest(id: second.id, title: "tcu live test (later)", span: .futureEvents))
    #expect(updated.title == "tcu live test (later)")
    let after = try await s.listEvents(ComputerUseIPCCalendarListEventsRequest(startDate: start, endDate: start.addingTimeInterval(3 * 86_400),
                                                                               calendarIDs: [calendarID], limit: 10))
    #expect(after.events.filter { $0.title == "tcu live test (later)" }.count == 2)
    #expect(after.events.filter { $0.title == "tcu live test" }.count == 1)
    for e in after.events where e.title.hasPrefix("tcu live test") {
        _ = try? await s.deleteEvent(ComputerUseIPCCalendarDeleteEventRequest(id: e.id, span: .futureEvents))
    }
    let gone = try await s.listEvents(ComputerUseIPCCalendarListEventsRequest(startDate: start, endDate: start.addingTimeInterval(3 * 86_400),
                                                                              calendarIDs: [calendarID], limit: 10))
    #expect(!gone.events.contains { $0.title.hasPrefix("tcu live test") })
}

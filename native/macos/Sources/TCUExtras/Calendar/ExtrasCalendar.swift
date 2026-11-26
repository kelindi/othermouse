import TCUProtocol

/// Registers the Calendar handlers.
enum ExtrasCalendar {
    static func register(into router: RequestRouter, service: CalendarService = CalendarService()) {
        router.register(ComputerUseIPCCalendarListCalendarsRequest.self) { _, _ in try await service.listCalendars() }
        router.register(ComputerUseIPCCalendarListEventsRequest.self) { req, _ in try await service.listEvents(req) }
        router.register(ComputerUseIPCCalendarGetEventRequest.self) { req, _ in try await service.getEvent(req) }
        router.register(ComputerUseIPCCalendarCreateEventRequest.self) { req, _ in try await service.createEvent(req) }
        router.register(ComputerUseIPCCalendarUpdateEventRequest.self) { req, _ in try await service.updateEvent(req) }
        router.register(ComputerUseIPCCalendarDeleteEventRequest.self) { req, _ in try await service.deleteEvent(req) }
    }
}

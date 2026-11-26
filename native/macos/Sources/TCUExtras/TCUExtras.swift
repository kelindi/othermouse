import TCUPerception
import TCUPolicy
import TCUProtocol

public enum TCUExtrasModule {
    public static func register(into router: RequestRouter) {
        ExtrasMessages.register(into: router)   // Messages + Contacts lookups
        ExtrasCalendar.register(into: router)
        ExtrasHistory.register(into: router)
        ExtrasRecordReplay.register(into: router)
        ExtrasAppshot.register(into: router)
        ExtrasLockScreen.register(into: router)
    }
}

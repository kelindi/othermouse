import EventKit
import Foundation

/// RFC 2445 RRULE value <-> EKRecurrenceRule. EventKit has no public string form, so we write our own.
/// Output is the value only (`FREQ=WEEKLY;BYDAY=MO,WE;COUNT=5`); input also accepts an `RRULE:` prefix.
enum RRule {
    private static let days = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]  // EKWeekday raw values 1…7
    private static let freqs: [(String, EKRecurrenceFrequency)] = [("DAILY", .daily), ("WEEKLY", .weekly), ("MONTHLY", .monthly), ("YEARLY", .yearly)]

    private static func until() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f
    }

    static func format(_ rule: EKRecurrenceRule) -> String {
        var parts = ["FREQ=" + (freqs.first { $0.1 == rule.frequency }?.0 ?? "DAILY")]
        if rule.interval > 1 { parts.append("INTERVAL=\(rule.interval)") }
        if let days = rule.daysOfTheWeek, !days.isEmpty {
            parts.append("BYDAY=" + days.map { ($0.weekNumber != 0 ? "\($0.weekNumber)" : "") + Self.days[$0.dayOfTheWeek.rawValue - 1] }
                .joined(separator: ","))
        }
        func list(_ key: String, _ values: [NSNumber]?) {
            if let values, !values.isEmpty { parts.append(key + "=" + values.map(\.stringValue).joined(separator: ",")) }
        }
        list("BYMONTH", rule.monthsOfTheYear)
        list("BYMONTHDAY", rule.daysOfTheMonth)
        list("BYWEEKNO", rule.weeksOfTheYear)
        list("BYYEARDAY", rule.daysOfTheYear)
        list("BYSETPOS", rule.setPositions)
        if let end = rule.recurrenceEnd {
            if end.occurrenceCount > 0 { parts.append("COUNT=\(end.occurrenceCount)") }
            else if let date = end.endDate { parts.append("UNTIL=" + until().string(from: date)) }
        }
        return parts.joined(separator: ";")
    }

    static func parse(_ text: String) throws -> EKRecurrenceRule {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.uppercased().hasPrefix("RRULE:") { s.removeFirst(6) }
        var fields: [String: String] = [:]
        for part in s.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            guard kv.count == 2 else { throw CalendarError.invalid("Invalid recurrence rule '\(text)'.") }
            fields[kv[0].uppercased()] = kv[1].uppercased()
        }
        guard let freq = freqs.first(where: { $0.0 == fields["FREQ"] })?.1 else {
            throw CalendarError.invalid("Invalid recurrence rule '\(text)': FREQ must be DAILY, WEEKLY, MONTHLY or YEARLY.")
        }
        func ints(_ key: String) throws -> [NSNumber]? {
            guard let v = fields[key] else { return nil }
            return try v.split(separator: ",").map {
                guard let n = Int($0) else { throw CalendarError.invalid("Invalid \(key) in recurrence rule '\(text)'.") }
                return NSNumber(value: n)
            }
        }
        let byDay = try fields["BYDAY"].map { v in
            try v.split(separator: ",").map { token -> EKRecurrenceDayOfWeek in
                let code = String(token.suffix(2))
                guard let i = days.firstIndex(of: code), let day = EKWeekday(rawValue: i + 1) else {
                    throw CalendarError.invalid("Invalid BYDAY in recurrence rule '\(text)'.")
                }
                let n = Int(token.dropLast(2)) ?? 0
                return n == 0 ? EKRecurrenceDayOfWeek(day) : EKRecurrenceDayOfWeek(day, weekNumber: n)
            }
        }
        var end: EKRecurrenceEnd?
        if let count = fields["COUNT"] {
            guard let n = Int(count), n > 0 else { throw CalendarError.invalid("Invalid COUNT in recurrence rule '\(text)'.") }
            end = EKRecurrenceEnd(occurrenceCount: n)
        } else if let u = fields["UNTIL"] {
            let dateOnly = DateFormatter()
            dateOnly.locale = Locale(identifier: "en_US_POSIX")
            dateOnly.dateFormat = "yyyyMMdd"
            guard let date = until().date(from: u) ?? dateOnly.date(from: u) else {
                throw CalendarError.invalid("Invalid UNTIL in recurrence rule '\(text)'.")
            }
            end = EKRecurrenceEnd(end: date)
        }
        let interval = Int(fields["INTERVAL"] ?? "1") ?? 0
        guard interval > 0 else { throw CalendarError.invalid("Invalid INTERVAL in recurrence rule '\(text)'.") }
        return EKRecurrenceRule(recurrenceWith: freq, interval: interval, daysOfTheWeek: byDay,
                                daysOfTheMonth: try ints("BYMONTHDAY"), monthsOfTheYear: try ints("BYMONTH"),
                                weeksOfTheYear: try ints("BYWEEKNO"), daysOfTheYear: try ints("BYYEARDAY"),
                                setPositions: try ints("BYSETPOS"), end: end)
    }
}

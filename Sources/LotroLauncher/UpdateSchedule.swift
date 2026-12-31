import Foundation

/// SSG releases updates while the worlds are down for maintenance, nearly always from 9:00 to 13:00 Eastern.
enum UpdateSchedule {
    private static let calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()

    /// Whether maintenance may have begun or ended since. A check in between may have been too early.
    static func mayHaveBroughtAnUpdate(since check: Date, by now: Date) -> Bool {
        [9, 13].contains { hour in
            calendar.nextDate(after: check, matching: DateComponents(hour: hour, minute: 0, second: 0), matchingPolicy: .nextTime).map { $0 <= now } ?? true
        }
    }
}

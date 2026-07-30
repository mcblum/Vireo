import Foundation

/// Send Later's preset times (0.0.55) — the SnoozePreset shape: pure
/// clock-injected date math, presets that would land too soon (or in the
/// past) drop out of the menu, `available` resolves what's worth offering.
/// Deliberately few options + Custom, per house minimalism.
enum SendSchedulePreset: CaseIterable {
    case inTwoHours        // +2 hours
    case thisEvening       // today 18:00
    case tomorrowMorning   // tomorrow 09:00
    case mondayMorning     // next Monday 09:00 (offered Fri–Sun only)

    var label: String {
        switch self {
        case .inTwoHours:      return "In 2 Hours"
        case .thisEvening:     return "This Evening"
        case .tomorrowMorning: return "Tomorrow Morning"
        case .mondayMorning:   return "Monday Morning"
        }
    }

    func date(from now: Date = Date(), calendar: Calendar = .current) -> Date? {
        switch self {
        case .inTwoHours:
            return now.addingTimeInterval(2 * 3600)
        case .thisEvening:
            let evening = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: now)!
            // Too close (or past) reads as "send now with extra steps" — drop it.
            return evening > now.addingTimeInterval(15 * 60) ? evening : nil
        case .tomorrowMorning:
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: now)!
            return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)
        case .mondayMorning:
            // Only meaningful across a weekend — and only Fri/Sat: on a
            // Sunday, "Monday Morning" IS "Tomorrow Morning" and the two
            // entries would name the identical instant (review find).
            let weekday = calendar.component(.weekday, from: now)   // 1 = Sunday
            guard weekday == 6 || weekday == 7 else { return nil }
            var next = now
            repeat {
                next = calendar.date(byAdding: .day, value: 1, to: next)!
            } while calendar.component(.weekday, from: next) != 2
            return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: next)
        }
    }

    /// The presets worth offering right now, with their resolved dates.
    static func available(from now: Date = Date(), calendar: Calendar = .current)
        -> [(preset: SendSchedulePreset, date: Date)] {
        allCases.compactMap { p in p.date(from: now, calendar: calendar).map { (p, $0) } }
    }

    /// Menu-row phrasing for a resolved fire date: "This Evening — 6:00 PM",
    /// "Tomorrow Morning — 9:00 AM". The absolute time keeps the promise
    /// concrete; the row label carries the intent.
    static func detail(for date: Date, calendar: Calendar = .current) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }
}

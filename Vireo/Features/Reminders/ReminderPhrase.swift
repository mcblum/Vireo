import Foundation

/// The reader banner's wording for a pending reminder — pure and clock-injected
/// so every band is unit-tested (ReminderPhraseTests):
///   later today      → "Reminder in 33 minutes" / "in 1 hour 5 minutes"
///   tomorrow         → "Reminder tomorrow at 4pm"
///   beyond tomorrow  → "Reminder on 4/23/2026 at 4:00pm"
///   overdue          → "Reminder due now" (the store fires within a minute)
enum ReminderPhrase {
    static func text(fire: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard fire > now else { return "Reminder due now" }
        if calendar.isDate(fire, inSameDayAs: now) {
            return "Reminder in \(relative(from: now, to: fire))"
        }
        // "Tomorrow" relative to the INJECTED clock — isDateInTomorrow reads
        // the wall clock, which silently diverged from `now` the day the real
        // calendar caught up with the tests' fixed anchor.
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           calendar.isDate(fire, inSameDayAs: tomorrow) {
            return "Reminder tomorrow at \(clock(fire, minutesAlways: false, calendar: calendar))"
        }
        let d = calendar.dateComponents([.month, .day, .year], from: fire)
        return "Reminder on \(d.month!)/\(d.day!)/\(d.year!) at \(clock(fire, minutesAlways: true, calendar: calendar))"
    }

    /// "33 minutes", "1 hour", "1 hour 5 minutes", "2 hours 10 minutes".
    /// Rounds UP to the next minute — "in 0 minutes" reads as a bug.
    private static func relative(from now: Date, to fire: Date) -> String {
        let totalMinutes = max(1, Int(ceil(fire.timeIntervalSince(now) / 60)))
        let hours = totalMinutes / 60, minutes = totalMinutes % 60
        func unit(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        if hours == 0 { return unit(minutes, "minute") }
        if minutes == 0 { return unit(hours, "hour") }
        return "\(unit(hours, "hour")) \(unit(minutes, "minute"))"
    }

    /// "4pm" (minutesAlways: false, on-the-hour) / "4:05pm" / "4:00pm"
    /// (minutesAlways: true). Deliberately the spec's compact style, not the
    /// locale formatter's "4:00 PM".
    private static func clock(_ date: Date, minutesAlways: Bool, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        let hour24 = c.hour ?? 0, minute = c.minute ?? 0
        let suffix = hour24 < 12 ? "am" : "pm"
        var hour = hour24 % 12
        if hour == 0 { hour = 12 }
        if minute == 0 && !minutesAlways { return "\(hour)\(suffix)" }
        return String(format: "%d:%02d%@", hour, minute, suffix)
    }
}

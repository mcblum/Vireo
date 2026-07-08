import XCTest
@testable import Vireo

/// The reader banner's reminder wording — every band, pinned.
final class ReminderPhraseTests: XCTestCase {
    private let cal = Calendar.current

    /// A fixed anchor mid-day so "+13h" stays inside the same calendar day.
    private var now: Date {
        cal.date(from: DateComponents(year: 2026, month: 7, day: 8, hour: 9, minute: 30))!
    }

    private func phrase(_ fire: Date) -> String {
        ReminderPhrase.text(fire: fire, now: now, calendar: cal)
    }

    func test_minutesOnly() {
        XCTAssertEqual(phrase(now.addingTimeInterval(33 * 60)), "Reminder in 33 minutes")
        XCTAssertEqual(phrase(now.addingTimeInterval(60)), "Reminder in 1 minute")
    }

    func test_hoursAndMinutes() {
        XCTAssertEqual(phrase(now.addingTimeInterval(65 * 60)), "Reminder in 1 hour 5 minutes")
        XCTAssertEqual(phrase(now.addingTimeInterval(2 * 3600)), "Reminder in 2 hours")
        XCTAssertEqual(phrase(now.addingTimeInterval(3 * 3600 + 10 * 60)), "Reminder in 3 hours 10 minutes")
    }

    func test_laterToday_staysRelative() {
        // 9:30 + 8h = 17:30, same day → relative, not "today at 5:30pm".
        XCTAssertEqual(phrase(now.addingTimeInterval(8 * 3600)), "Reminder in 8 hours")
    }

    func test_tomorrow_usesClock() {
        let fourPM = cal.date(from: DateComponents(year: 2026, month: 7, day: 9, hour: 16, minute: 0))!
        XCTAssertEqual(phrase(fourPM), "Reminder tomorrow at 4pm")
        let fourOhFive = cal.date(from: DateComponents(year: 2026, month: 7, day: 9, hour: 16, minute: 5))!
        XCTAssertEqual(phrase(fourOhFive), "Reminder tomorrow at 4:05pm")
        let morning = cal.date(from: DateComponents(year: 2026, month: 7, day: 9, hour: 8, minute: 0))!
        XCTAssertEqual(phrase(morning), "Reminder tomorrow at 8am")
    }

    func test_beyondTomorrow_usesDate_minutesAlways() {
        let fire = cal.date(from: DateComponents(year: 2026, month: 4, day: 23, hour: 16, minute: 0))!
        // (Past date vs anchor, but the band logic only checks today/tomorrow —
        // use a future one for realism.)
        let future = cal.date(from: DateComponents(year: 2027, month: 4, day: 23, hour: 16, minute: 0))!
        XCTAssertEqual(ReminderPhrase.text(fire: future, now: now, calendar: cal),
                       "Reminder on 4/23/2027 at 4:00pm")
        _ = fire
    }

    func test_midnightNoon_hourForm() {
        let noon = cal.date(from: DateComponents(year: 2026, month: 7, day: 9, hour: 12, minute: 0))!
        XCTAssertEqual(phrase(noon), "Reminder tomorrow at 12pm")
        let midnight = cal.date(from: DateComponents(year: 2026, month: 7, day: 9, hour: 0, minute: 0))!
        XCTAssertEqual(phrase(midnight), "Reminder tomorrow at 12am")
    }

    func test_overdue() {
        XCTAssertEqual(phrase(now.addingTimeInterval(-60)), "Reminder due now")
    }
}

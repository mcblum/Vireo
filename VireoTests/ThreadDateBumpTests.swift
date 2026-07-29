import XCTest
@testable import Vireo

/// The Gmail-style reply bump: a thread's client-side rewritten date must carry a
/// relative string indistinguishable from notmuch's own rendering.
final class ThreadDateBumpTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_782_995_000)   // Jul 2 2026, morning

    private func summary(date: Date) -> ThreadSummary {
        ThreadSummary(threadID: "000cd59", topMessageID: "x@y", authors: "Matt",
                      subject: "Test", date: date, dateRelative: "orig",
                      tags: ["inbox"], matched: 2, total: 5)
    }

    func testWithDateRewritesDateAndRelative() {
        let bumped = summary(date: now.addingTimeInterval(-86400))
            .withDate(now.addingTimeInterval(-120), now: now)
        XCTAssertEqual(bumped.date, now.addingTimeInterval(-120))
        XCTAssertEqual(bumped.dateRelative, "2 mins. ago")
        XCTAssertEqual(bumped.threadID, "000cd59")   // identity preserved
        XCTAssertEqual(bumped.matched, 2)
    }

    func testMinutesAgo() {
        XCTAssertEqual(ThreadSummary.relativeString(for: now.addingTimeInterval(-35 * 60), now: now),
                       "35 mins. ago")
    }

    func testUnderTwoMinutesIsJustNow() {
        // "0 mins. ago" / "1 mins. ago" read weird (owner, 2026-07-29).
        XCTAssertEqual(ThreadSummary.relativeString(for: now.addingTimeInterval(-10), now: now),
                       "Just now")
        XCTAssertEqual(ThreadSummary.relativeString(for: now.addingTimeInterval(-119), now: now),
                       "Just now")
        XCTAssertEqual(ThreadSummary.relativeString(for: now.addingTimeInterval(-121), now: now),
                       "2 mins. ago")
    }

    func testNotmuchRenderedFreshDatesNormalizeToJustNow() {
        // Most rows carry notmuch's own rendering — the display accessor must
        // agree with the client-side strings above.
        XCTAssertEqual(ThreadSummary.displayNormalized("0 mins. ago"), "Just now")
        XCTAssertEqual(ThreadSummary.displayNormalized("1 mins. ago"), "Just now")
        XCTAssertEqual(ThreadSummary.displayNormalized("2 mins. ago"), "2 mins. ago")
        XCTAssertEqual(ThreadSummary.displayNormalized("Yest. 17:47"), "Yest. 17:47")
        XCTAssertEqual(summary(date: now).dateRelativeDisplay, "orig")
    }

    func testTodayShowsTime() {
        let cal = Calendar.current
        let earlier = cal.date(byAdding: .hour, value: -3, to: now)!
        guard cal.isDate(earlier, inSameDayAs: now) else { return }   // guard against midnight-adjacent runs
        XCTAssertTrue(ThreadSummary.relativeString(for: earlier, now: now).hasPrefix("Today "))
    }

    func testYesterdayShowsYestPrefix() {
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        XCTAssertTrue(ThreadSummary.relativeString(for: yesterday, now: now).hasPrefix("Yest. "))
    }

    func testWithinWeekShowsWeekday() {
        let d = now.addingTimeInterval(-4 * 86400)
        let s = ThreadSummary.relativeString(for: d, now: now)
        XCTAssertTrue(s.contains("."), "expected weekday-style '\(s)'")
        XCTAssertFalse(s.hasPrefix("Yest."))
    }

    func testSameYearShowsMonthDay() {
        let d = now.addingTimeInterval(-40 * 86400)   // late May 2026
        let s = ThreadSummary.relativeString(for: d, now: now)
        XCTAssertTrue(s.contains("May") || s.contains("June"), "got '\(s)'")
    }

    func testOlderYearShowsISO() {
        let d = now.addingTimeInterval(-400 * 86400)
        XCTAssertTrue(ThreadSummary.relativeString(for: d, now: now).hasPrefix("2025-"))
    }
}

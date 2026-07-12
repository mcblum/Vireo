import XCTest
@testable import Vireo

/// The MCP `test_workflow` histogram's date-bucketing (WORKFLOWS.md §MCP):
/// pure, injected-clock, no notmuch — the same style as
/// `WorkflowScheduler`'s `dueSlot` tests. The `notmuch count` piece
/// (`AppState.workflowHistogram`) has no test harness (no test constructs a
/// live AppState/notmuch), so only the bucketing math is unit-tested here;
/// the count-per-bucket wiring is exercised live.
final class WorkflowHistogramTests: XCTestCase {

    private let utc = TimeZone(identifier: "UTC")!
    private func calendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        return cal
    }

    private func date(_ iso: String) -> Date {
        let f = ISO8601DateFormatter()
        f.timeZone = utc
        return f.date(from: iso)!
    }

    func test_sevenDays_newestFirst_endingToday() {
        let now = date("2026-07-12T15:00:00Z")
        let days = WorkflowHistogramDates.recentDayStrings(days: 7, now: now, calendar: calendar())
        XCTAssertEqual(days, ["2026-07-12", "2026-07-11", "2026-07-10", "2026-07-09",
                              "2026-07-08", "2026-07-07", "2026-07-06"])
    }

    func test_zeroDays_isEmpty() {
        XCTAssertEqual(WorkflowHistogramDates.recentDayStrings(days: 0, now: Date(), calendar: calendar()), [])
    }

    func test_negativeDays_isEmpty() {
        XCTAssertEqual(WorkflowHistogramDates.recentDayStrings(days: -3, now: Date(), calendar: calendar()), [])
    }

    func test_oneDay_isJustToday() {
        let now = date("2026-07-12T09:00:00Z")
        XCTAssertEqual(WorkflowHistogramDates.recentDayStrings(days: 1, now: now, calendar: calendar()),
                       ["2026-07-12"])
    }

    func test_crossesMonthBoundary() {
        let now = date("2026-08-02T00:00:00Z")
        let days = WorkflowHistogramDates.recentDayStrings(days: 4, now: now, calendar: calendar())
        XCTAssertEqual(days, ["2026-08-02", "2026-08-01", "2026-07-31", "2026-07-30"])
    }

    // MARK: - WorkflowHistogram / WorkflowHistogramBucket value semantics

    func test_bucket_equality_isByDateAndCount() {
        XCTAssertEqual(WorkflowHistogramBucket(date: "2026-07-12", count: 3),
                       WorkflowHistogramBucket(date: "2026-07-12", count: 3))
        XCTAssertNotEqual(WorkflowHistogramBucket(date: "2026-07-12", count: 3),
                          WorkflowHistogramBucket(date: "2026-07-12", count: 4))
    }
}

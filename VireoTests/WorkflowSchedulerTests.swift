import XCTest
@testable import Vireo

/// The `scheduled` trigger's timing math (pure, injected clock/calendar):
/// next-fire computation, the window a run dedupes by, and the one due-slot
/// rule shared by the live timer wake and the launch/sleep catch-up —
/// including the v1 missed-fire rule (run if ≤ grace stale, else skip;
/// at most ONE catch-up, windows never stack).
final class WorkflowSchedulerTests: XCTestCase {

    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Chicago")!
        return c
    }()

    /// A fixed clock: 2026-07-12 at the given local time.
    private func date(hour: Int, minute: Int = 0, day: Int = 12) -> Date {
        cal.date(from: DateComponents(year: 2026, month: 7, day: day,
                                      hour: hour, minute: minute))!
    }

    // MARK: - parseTime

    func test_parseTime_acceptsValid24hClock_rejectsGarbage() {
        XCTAssertEqual(WorkflowSchedule.parseTime("17:00")?.hour, 17)
        XCTAssertEqual(WorkflowSchedule.parseTime("00:00")?.minute, 0)
        XCTAssertEqual(WorkflowSchedule.parseTime("23:59")?.minute, 59)
        XCTAssertNil(WorkflowSchedule.parseTime("24:00"))
        XCTAssertNil(WorkflowSchedule.parseTime("17:60"))
        XCTAssertNil(WorkflowSchedule.parseTime("5pm"))
        XCTAssertNil(WorkflowSchedule.parseTime("17"))
        XCTAssertNil(WorkflowSchedule.parseTime(""))
    }

    // MARK: - nextFire

    func test_nextFire_todayWhenStillAhead_tomorrowWhenPast() {
        let schedule = WorkflowSchedule.daily(at: "17:00")
        XCTAssertEqual(schedule.nextFire(after: date(hour: 9), calendar: cal),
                       date(hour: 17), "before today's time → today")
        XCTAssertEqual(schedule.nextFire(after: date(hour: 20), calendar: cal),
                       date(hour: 17, day: 13), "past today's time → tomorrow")
        XCTAssertEqual(schedule.nextFire(after: date(hour: 17), calendar: cal),
                       date(hour: 17, day: 13), "STRICTLY after — exactly at the slot arms for tomorrow")
    }

    func test_nextFire_invalidOrUnknownShapes_neverFire() {
        XCTAssertNil(WorkflowSchedule.daily(at: "25:99").nextFire(after: date(hour: 9), calendar: cal))
        XCTAssertNil(WorkflowSchedule.unknown(kind: "weekly").nextFire(after: date(hour: 9), calendar: cal))
    }

    // MARK: - lastSlot (the window)

    func test_lastSlot_todayOnceReached_yesterdayBefore() {
        let schedule = WorkflowSchedule.daily(at: "17:00")
        XCTAssertEqual(schedule.lastSlot(at: date(hour: 20), calendar: cal), date(hour: 17))
        XCTAssertEqual(schedule.lastSlot(at: date(hour: 17), calendar: cal), date(hour: 17),
                       "AT the slot counts — the timer fires a beat past it")
        XCTAssertEqual(schedule.lastSlot(at: date(hour: 9), calendar: cal),
                       date(hour: 17, day: 11), "not reached today yet → yesterday's window")
    }

    // MARK: - dueSlot (one rule for timer wake AND catch-up)

    func test_dueSlot_liveTimerWake_runsTheSlotOnce() {
        let schedule = WorkflowSchedule.daily(at: "17:00")
        let yesterday = date(hour: 17, day: 11)
        // The timer fires a beat after 17:00; last run covered yesterday.
        let slot = WorkflowScheduleRule.dueSlot(schedule: schedule, lastFire: yesterday,
                                                now: date(hour: 17, minute: 1), calendar: cal)
        XCTAssertEqual(slot, date(hour: 17))
        // Re-fire inside the same window (relaunch, spurious wake): the slot
        // was recorded at run start, so it is never due twice.
        XCTAssertNil(WorkflowScheduleRule.dueSlot(schedule: schedule, lastFire: date(hour: 17),
                                                  now: date(hour: 17, minute: 30), calendar: cal),
                     "at-most-once per window, even across relaunch/refire")
    }

    func test_dueSlot_missedFire_runsWithinGrace_skipsBeyond() {
        let schedule = WorkflowSchedule.daily(at: "02:00")
        let previousRun = date(hour: 2, day: 11)
        // App closed at 02:00, opened 09:00 — 7h stale, inside the 12h grace.
        XCTAssertEqual(WorkflowScheduleRule.dueSlot(schedule: schedule, lastFire: previousRun,
                                                    now: date(hour: 9), calendar: cal),
                       date(hour: 2), "a nightly sweep still runs on a morning launch")
        // Opened 20:00 — 18h stale, past grace: skip; the next 02:00 fires normally.
        XCTAssertNil(WorkflowScheduleRule.dueSlot(schedule: schedule, lastFire: previousRun,
                                                  now: date(hour: 20), calendar: cal),
                     "too stale — skipped, never run at a wildly wrong time of day")
        // Exactly at the grace boundary still runs (≤, not <).
        XCTAssertEqual(WorkflowScheduleRule.dueSlot(schedule: schedule, lastFire: previousRun,
                                                    now: date(hour: 14), calendar: cal),
                       date(hour: 2))
    }

    func test_dueSlot_daysClosed_atMostOneCatchUp() {
        // Closed for a week: only the LATEST slot is considered — windows
        // never stack into seven sweeps at launch.
        let schedule = WorkflowSchedule.daily(at: "02:00")
        let lastWeek = date(hour: 2, day: 5)
        let slot = WorkflowScheduleRule.dueSlot(schedule: schedule, lastFire: lastWeek,
                                                now: date(hour: 9), calendar: cal)
        XCTAssertEqual(slot, date(hour: 2), "one catch-up, the most recent window only")
    }

    func test_dueSlot_neverPrimed_neverDue() {
        // Enabling primes the stamp to "now" — an unprimed workflow must never
        // fire (the no-storm-at-enable rule); the scheduler self-heals by
        // priming, and the first fire is the next scheduled time.
        XCTAssertNil(WorkflowScheduleRule.dueSlot(schedule: .daily(at: "17:00"), lastFire: nil,
                                                  now: date(hour: 20), calendar: cal))
    }

    func test_dueSlot_primedAfterTheSlot_waitsForTheNextOne() {
        // Enabled at 17:05 with a 17:00 schedule: today's window is already
        // covered by the priming stamp — first run is tomorrow 17:00.
        let schedule = WorkflowSchedule.daily(at: "17:00")
        XCTAssertNil(WorkflowScheduleRule.dueSlot(schedule: schedule,
                                                  lastFire: date(hour: 17, minute: 5),
                                                  now: date(hour: 18), calendar: cal))
        XCTAssertEqual(schedule.nextFire(after: date(hour: 17, minute: 5), calendar: cal),
                       date(hour: 17, day: 13))
    }

    func test_dueSlot_unknownShape_neverDue() {
        XCTAssertNil(WorkflowScheduleRule.dueSlot(schedule: .unknown(kind: "weekly"),
                                                  lastFire: .distantPast,
                                                  now: date(hour: 9), calendar: cal),
                     "a parked shape can never fire, whatever the state says")
    }
}

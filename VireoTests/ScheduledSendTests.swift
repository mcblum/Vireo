import XCTest
@testable import Vireo

/// Send Later's timing engine (0.0.55): the DraftStore record is the truth,
/// the engine is the running mirror. These tests drive it entirely through
/// spy hooks — no SMTP, no timers beyond what a test arms itself, no real
/// store. All @MainActor (the engine is).
@MainActor
final class ScheduledSendEngineTests: XCTestCase {

    private final class Spy {
        var saved: [UUID] = []
        var fired: [UUID] = []
        var failures: [(subject: String, error: String)] = []
        var busyIDs: Set<UUID> = []
    }

    private func makeEngine() -> (ScheduledSendEngine, Spy) {
        let engine = ScheduledSendEngine()
        let spy = Spy()
        engine.hooks = ScheduledSendEngine.Hooks(
            saveDraft: { spy.saved.append($0.id) },
            fire: { spy.fired.append($0.id) },
            notifyFailure: { spy.failures.append(($0, $1)) },
            isDraftBusy: { spy.busyIDs.contains($0) })
        return (engine, spy)
    }

    private func draft(subject: String = "Hello", at date: Date? = nil) -> ComposeDraft {
        let d = ComposeDraft(subject: subject)
        d.scheduledAt = date
        return d
    }

    /// Poll for an async condition (H4: poll, never sleep-guess) — the fire
    /// hook runs on a MainActor Task the engine spawns. Deadline 10s: polls
    /// return the moment the condition holds, so a generous ceiling costs
    /// nothing on success — the old 2s ceiling flaked once on a heavily
    /// loaded machine during the 0.0.55 cut.
    private func waitUntil(_ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !cond() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(cond(), "condition never became true")
    }

    // MARK: - Scheduling

    func testScheduleStampsSavesAndSorts() {
        let (engine, spy) = makeEngine()
        let later = draft(subject: "second")
        let sooner = draft(subject: "first")
        engine.schedule(later, at: Date(timeIntervalSinceNow: 7200))
        engine.schedule(sooner, at: Date(timeIntervalSinceNow: 3600))
        XCTAssertEqual(engine.drafts.map(\.subject), ["first", "second"])
        XCTAssertEqual(Set(spy.saved), Set([later.id, sooner.id]))
        XCTAssertNotNil(later.scheduledAt)
    }

    func testCancelClearsTheScheduleAndReturnsTheDraft() {
        let (engine, _) = makeEngine()
        let d = draft()
        engine.schedule(d, at: Date(timeIntervalSinceNow: 3600))
        let back = engine.cancel(d.id)
        XCTAssertNotNil(back)
        XCTAssertNil(back?.scheduledAt)
        XCTAssertNil(back?.sendError)
        XCTAssertTrue(engine.drafts.isEmpty)
        XCTAssertNil(engine.cancel(d.id))   // unknown id → nil, no crash
    }

    // MARK: - Firing

    func testProcessDueFiresOverdueAndSkipsFuture() async {
        let (engine, spy) = makeEngine()
        let due = draft(subject: "due")
        let future = draft(subject: "future")
        engine.schedule(due, at: Date(timeIntervalSinceNow: -60))
        engine.schedule(future, at: Date(timeIntervalSinceNow: 3600))
        engine.processDue()
        await waitUntil { spy.fired == [due.id] }
        XCTAssertEqual(engine.drafts.map(\.subject), ["future"])
    }

    func testOverdueAlwaysFires_appleMailParity() async {
        // The ruling: a send scheduled for 9am with the app closed until 2pm
        // (or 2pm next WEEK) still sends at catch-up — no staleness parking.
        let (engine, spy) = makeEngine()
        let veryStale = draft(subject: "last week")
        veryStale.scheduledAt = Date(timeIntervalSinceNow: -7 * 86_400)
        engine.start(with: [veryStale])
        await waitUntil { spy.fired == [veryStale.id] }
    }

    func testParkedFailureIsNeverReFiredByTheSweep() async {
        let (engine, spy) = makeEngine()
        let d = draft(subject: "broken")
        engine.schedule(d, at: Date(timeIntervalSinceNow: -60))
        engine.parkFailed(d, error: "SMTP said no")
        spy.fired.removeAll()
        engine.processDue()
        try? await Task.sleep(nanoseconds: 100_000_000)   // give a wrong fire time to happen
        XCTAssertTrue(spy.fired.isEmpty)          // parked = visible, not retried
        XCTAssertEqual(engine.drafts.first?.sendError, "SMTP said no")
        XCTAssertEqual(spy.failures.map(\.subject), ["broken"])
    }

    func testSendNowRetriesAParkedFailure() async {
        let (engine, spy) = makeEngine()
        let d = draft(subject: "retry me")
        engine.schedule(d, at: Date(timeIntervalSinceNow: -60))
        engine.parkFailed(d, error: "flaky network")
        spy.fired.removeAll()
        engine.sendNow(d.id)
        await waitUntil { spy.fired == [d.id] }
        XCTAssertTrue(engine.drafts.isEmpty)
    }

    func testDoubleFireIsIdempotent() async {
        // The precise wake and the sweep can both reach a due draft in the
        // same second — exactly one fire may result.
        let (engine, spy) = makeEngine()
        let d = draft()
        engine.schedule(d, at: Date(timeIntervalSinceNow: -1))
        engine.processDue()
        engine.processDue()
        await waitUntil { !spy.fired.isEmpty }
        try? await Task.sleep(nanoseconds: 100_000_000)   // a second fire would land in this window
        XCTAssertEqual(spy.fired, [d.id])
    }

    func testBusyDraftDefersButStaysBooked() async {
        // The mid-edit deferral (ruling 2026-07-30): a due draft OPEN in the
        // composer never fires under the user's cursor — the entry stays
        // booked, and the next sweep after close fires it.
        let (engine, spy) = makeEngine()
        let d = draft(subject: "being edited")
        engine.schedule(d, at: Date(timeIntervalSinceNow: -60))
        spy.busyIDs = [d.id]
        engine.processDue()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(spy.fired.isEmpty)
        XCTAssertEqual(engine.drafts.map(\.id), [d.id])   // still booked
        spy.busyIDs = []
        engine.processDue()
        await waitUntil { spy.fired == [d.id] }
    }

    func testForgetDropsTheMirrorWithoutTouchingTheDraft() {
        let (engine, _) = makeEngine()
        let d = draft()
        engine.schedule(d, at: Date(timeIntervalSinceNow: 3600))
        engine.forget(d.id)
        XCTAssertTrue(engine.drafts.isEmpty)
        XCTAssertNotNil(d.scheduledAt)   // discard's cleanup, not forget's
    }

    func testEmptyNoSubjectFailureNotifiesWithPlaceholder() {
        let (engine, spy) = makeEngine()
        let d = draft(subject: "")
        engine.parkFailed(d, error: "boom")
        XCTAssertEqual(spy.failures.first?.subject, "(no subject)")
    }
}

/// The Send Later menu's preset math — pure, clock-injected, SnoozePreset's
/// conventions (too-soon options drop out; weekday rules pinned).
final class SendSchedulePresetTests: XCTestCase {

    private let calendar = Calendar(identifier: .gregorian)

    /// Wed 2026-07-08 09:30 local — the ReminderPhraseTests anchor.
    private var wednesdayMorning: Date {
        calendar.date(from: DateComponents(year: 2026, month: 7, day: 8, hour: 9, minute: 30))!
    }

    /// Fri 2026-07-10 16:00 local.
    private var fridayAfternoon: Date {
        calendar.date(from: DateComponents(year: 2026, month: 7, day: 10, hour: 16, minute: 0))!
    }

    func testInTwoHoursIsAlwaysAvailable() {
        let date = SendSchedulePreset.inTwoHours.date(from: wednesdayMorning, calendar: calendar)
        XCTAssertEqual(date, wednesdayMorning.addingTimeInterval(7200))
    }

    func testThisEveningResolvesToSixPM() {
        let date = SendSchedulePreset.thisEvening.date(from: wednesdayMorning, calendar: calendar)
        XCTAssertEqual(calendar.component(.hour, from: date!), 18)
        XCTAssertTrue(calendar.isDate(date!, inSameDayAs: wednesdayMorning))
    }

    func testThisEveningDropsOutWhenTooClose() {
        let almostSix = calendar.date(from: DateComponents(year: 2026, month: 7, day: 8,
                                                           hour: 17, minute: 50))!
        XCTAssertNil(SendSchedulePreset.thisEvening.date(from: almostSix, calendar: calendar))
    }

    func testTomorrowMorningIsNineAMNextDay() {
        let date = SendSchedulePreset.tomorrowMorning.date(from: wednesdayMorning, calendar: calendar)!
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        XCTAssertEqual(parts.day, 9)      // Wed Jul 8 → Thu Jul 9
        XCTAssertEqual(parts.hour, 9)
        XCTAssertEqual(parts.minute, 0)
    }

    func testMondayMorningOnlyOffersFridayAndSaturday() {
        XCTAssertNil(SendSchedulePreset.mondayMorning.date(from: wednesdayMorning, calendar: calendar))
        // Sunday: "Monday Morning" would duplicate "Tomorrow Morning" for the
        // identical instant — dropped (review find).
        let sunday = calendar.date(from: DateComponents(year: 2026, month: 7, day: 12, hour: 10))!
        XCTAssertNil(SendSchedulePreset.mondayMorning.date(from: sunday, calendar: calendar))
        let monday = SendSchedulePreset.mondayMorning.date(from: fridayAfternoon, calendar: calendar)!
        let parts = calendar.dateComponents([.month, .day, .hour, .weekday], from: monday)
        XCTAssertEqual(parts.weekday, 2)  // Monday
        XCTAssertEqual(parts.day, 13)     // Fri Jul 10 → Mon Jul 13
        XCTAssertEqual(parts.hour, 9)
    }

    func testAvailableNeverOffersAPastDate() {
        for anchor in [wednesdayMorning, fridayAfternoon] {
            for option in SendSchedulePreset.available(from: anchor, calendar: calendar) {
                XCTAssertGreaterThan(option.date, anchor)
            }
        }
    }

    // MARK: - sendsLabel (the composer footer's "Sends …" text, 0.0.76)
    //
    // The trailing time-of-day comes from the existing `detail(for:)` (system
    // locale/12-24h setting, unchanged) — assertions compute it the SAME way
    // rather than hardcoding "6:00 PM", so these pin only the NEW day-word
    // logic (Today / Tomorrow / weekday) and stay locale-agnostic on CI.

    func testSendsLabel_sameDayReadsToday() {
        let fireDate = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: wednesdayMorning)!
        let expected = "Today \(SendSchedulePreset.detail(for: fireDate, calendar: calendar))"
        XCTAssertEqual(SendSchedulePreset.sendsLabel(for: fireDate, now: wednesdayMorning, calendar: calendar),
                       expected)
    }

    func testSendsLabel_nextDayReadsTomorrow() {
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: wednesdayMorning)!
        let fireDate = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)!
        let expected = "Tomorrow \(SendSchedulePreset.detail(for: fireDate, calendar: calendar))"
        XCTAssertEqual(SendSchedulePreset.sendsLabel(for: fireDate, now: wednesdayMorning, calendar: calendar),
                       expected)
    }

    func testSendsLabel_furtherOutReadsTheWeekdayAbbreviation() {
        // Wed Jul 8 → the following Monday, Jul 13 — far enough out that
        // neither "Today" nor "Tomorrow" applies. The weekday abbreviation is
        // pinned to en_US_POSIX in the implementation, so "Mon" is
        // deterministic regardless of the runner's locale.
        let monday = calendar.date(from: DateComponents(year: 2026, month: 7, day: 13, hour: 9, minute: 0))!
        let expected = "Mon \(SendSchedulePreset.detail(for: monday, calendar: calendar))"
        XCTAssertEqual(SendSchedulePreset.sendsLabel(for: monday, now: wednesdayMorning, calendar: calendar),
                       expected)
    }
}

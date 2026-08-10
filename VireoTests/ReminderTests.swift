import XCTest
@testable import Vireo

/// Snooze presets + the reminder store's persistence/due/scheduling logic.
final class ReminderTests: XCTestCase {

    private var cal: Calendar { Calendar.current }

    private func date(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int = 0) -> Date {
        cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
    }

    // MARK: presets

    func test_shortPresets_areFixedOffsets() {
        let now = date(2026, 7, 3, 9)
        XCTAssertEqual(SnoozePreset.thirtyMinutes.date(from: now), now.addingTimeInterval(30 * 60))
        XCTAssertEqual(SnoozePreset.oneHour.date(from: now), now.addingTimeInterval(3600))
    }

    func test_thisEvening_isSixPM_droppedOncePast() {
        XCTAssertEqual(SnoozePreset.thisEvening.date(from: date(2026, 7, 3, 9)), date(2026, 7, 3, 18))
        // 17:50 — under the 15-minute floor → dropped.
        XCTAssertNil(SnoozePreset.thisEvening.date(from: date(2026, 7, 3, 17, 50)))
        XCTAssertNil(SnoozePreset.thisEvening.date(from: date(2026, 7, 3, 21)))
    }

    func test_tomorrowMorning_isEightAM() {
        XCTAssertEqual(SnoozePreset.tomorrowMorning.date(from: date(2026, 7, 3, 22)), date(2026, 7, 4, 8))
    }

    func test_available_dropsPastPresets_keepsOrder() {
        let evening = date(2026, 7, 3, 20)   // past 18:00
        let options = SnoozePreset.available(from: evening).map(\.preset)
        XCTAssertEqual(options, [.thirtyMinutes, .oneHour, .tomorrowMorning])
    }

    // MARK: store

    /// Records schedule/cancel calls instead of touching the system center —
    /// the test host is the real, notification-authorized Vireo, and a banner
    /// scheduled here fires on a real Mac an hour after the run.
    @MainActor
    private final class SpyScheduler: NotificationScheduling {
        var scheduled: [MailReminder] = []
        var cancelled: [String] = []
        func schedule(_ reminder: MailReminder) { scheduled.append(reminder) }
        func cancel(identifiers: [String]) { cancelled.append(contentsOf: identifiers) }
    }

    private func temporaryStoreURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("reminders-test-\(UUID().uuidString).json")
    }

    @MainActor
    func test_store_persistsAndFindsDue() throws {
        let url = temporaryStoreURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let store = ReminderStore(url: url, scheduler: SpyScheduler())
        let past = MailReminder(kind: .snooze, messageID: "m1", subject: "s", sender: "a",
                                fireDate: Date(timeIntervalSinceNow: -60), selector: "thread:t1")
        let future = MailReminder(kind: .reminder, messageID: "m2", subject: "s2", sender: "b",
                                  fireDate: Date(timeIntervalSinceNow: 3600))
        store.add(past)
        store.add(future)

        XCTAssertEqual(store.due().map(\.messageID), ["m1"])
        XCTAssertEqual(store.pending(forMessageID: "m2")?.kind, .reminder)
        XCTAssertEqual(store.snoozedMessageIDs, ["m1"])

        // Reload from disk — the schedule survives a relaunch.
        let reloaded = ReminderStore(url: url, scheduler: SpyScheduler())
        XCTAssertEqual(Set(reloaded.items.map(\.messageID)), ["m1", "m2"])
        XCTAssertEqual(reloaded.items.first { $0.messageID == "m1" }?.selector, "thread:t1")

        store.remove(past.id)
        XCTAssertNil(store.pending(forMessageID: "m1"))
    }

    @MainActor
    func test_store_schedulesOnlyFutureBanners_andCancelsByUUID() throws {
        let url = temporaryStoreURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let spy = SpyScheduler()
        let store = ReminderStore(url: url, scheduler: spy)
        let past = MailReminder(kind: .snooze, messageID: "m1", subject: "s", sender: "a",
                                fireDate: Date(timeIntervalSinceNow: -60))
        let future = MailReminder(kind: .reminder, messageID: "m2", subject: "s2", sender: "b",
                                  fireDate: Date(timeIntervalSinceNow: 3600))
        store.add(past)
        store.add(future)
        XCTAssertEqual(spy.scheduled.map(\.id), [future.id],
                       "a past fire date must never reach the scheduler")

        // The pre-fire wake removes the entry but keeps the banner — macOS
        // still announces it on schedule.
        store.remove(past.id, cancelNotification: false)
        XCTAssertTrue(spy.cancelled.isEmpty)

        // A plain remove cancels the pending banner by the reminder's UUID.
        store.remove(future.id)
        XCTAssertEqual(spy.cancelled, [future.id.uuidString])
    }
}

/// What a banner's hour-defer button means, by the banner's origin (the
/// 2026-08-07 Breck ruling): a REMINDER's ping defers the PING — the mail
/// keeps its inbox place; only a SNOOZE wake (or an unknown/legacy banner)
/// re-snoozes the thread.
final class HourDeferTests: XCTestCase {

    func test_reminderBanner_defersThePing() {
        XCTAssertEqual(NotificationDelegate.hourDefer(forBannerKind: "reminder"), .reRemind)
    }

    func test_snoozeWakeBanner_reSnoozesTheThread() {
        XCTAssertEqual(NotificationDelegate.hourDefer(forBannerKind: "snooze"), .reSnooze)
    }

    func test_legacyBannerWithoutKind_fallsBackToSnooze() {
        XCTAssertEqual(NotificationDelegate.hourDefer(forBannerKind: nil), .reSnooze)
        XCTAssertEqual(NotificationDelegate.hourDefer(forBannerKind: "garbage"), .reSnooze)
    }
}

import XCTest
@testable import Vireo

/// Snooze presets + the reminder store's persistence/due logic.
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

    @MainActor
    func test_store_persistsAndFindsDue() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("reminders-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let store = ReminderStore(url: url)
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
        let reloaded = ReminderStore(url: url)
        XCTAssertEqual(Set(reloaded.items.map(\.messageID)), ["m1", "m2"])
        XCTAssertEqual(reloaded.items.first { $0.messageID == "m1" }?.selector, "thread:t1")

        store.remove(past.id)
        XCTAssertNil(store.pending(forMessageID: "m1"))
    }
}

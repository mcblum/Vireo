import XCTest
@testable import Vireo

final class SyncIntervalTests: XCTestCase {

    /// A private, isolated defaults domain so these tests never touch the real app prefs.
    private func makeDefaults() -> UserDefaults {
        let suite = "SyncIntervalTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    func testDefaultsToFiveMinutesWhenUnset() {
        let d = makeDefaults()
        XCTAssertEqual(SyncInterval.minutes(from: d), 5)
        XCTAssertEqual(SyncInterval.seconds(from: d), 300)
    }

    func testFloorsAtOneMinute() {
        let d = makeDefaults()
        d.set(0, forKey: SyncInterval.storageKey)
        XCTAssertEqual(SyncInterval.minutes(from: d), 1)
        d.set(-30, forKey: SyncInterval.storageKey)
        XCTAssertEqual(SyncInterval.minutes(from: d), 1)
    }

    func testCapsAtMaximum() {
        let d = makeDefaults()
        d.set(9999, forKey: SyncInterval.storageKey)
        XCTAssertEqual(SyncInterval.minutes(from: d), SyncInterval.maxMinutes)
    }

    func testHonorsInRangeValue() {
        let d = makeDefaults()
        d.set(15, forKey: SyncInterval.storageKey)
        XCTAssertEqual(SyncInterval.minutes(from: d), 15)
        XCTAssertEqual(SyncInterval.seconds(from: d), 900)
    }

    func testClampBounds() {
        XCTAssertEqual(SyncInterval.clamp(0), SyncInterval.minMinutes)
        XCTAssertEqual(SyncInterval.clamp(1), 1)
        XCTAssertEqual(SyncInterval.clamp(60), 60)
        XCTAssertEqual(SyncInterval.clamp(SyncInterval.maxMinutes + 1), SyncInterval.maxMinutes)
    }
}

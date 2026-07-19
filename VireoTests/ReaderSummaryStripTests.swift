import XCTest
@testable import Vireo

/// The Settings ▸ Appearance ▸ "Summary in message view" toggle's read path:
/// the pure visibility pin the reader's summary strip renders from, and the
/// storage key it persists under.
final class ReaderSummaryStripTests: XCTestCase {

    func testStripShowsOnlyWhenEverySignalAgrees() {
        XCTAssertTrue(ReaderView.showsSummaryStrip(userEnabled: true,
                                                   summariesConfigured: true,
                                                   hasLoadedThread: true))
    }

    func testUserToggleAloneHidesTheStrip() {
        // The new Appearance setting: everything else ready, toggle OFF.
        XCTAssertFalse(ReaderView.showsSummaryStrip(userEnabled: false,
                                                    summariesConfigured: true,
                                                    hasLoadedThread: true))
    }

    func testAssistantPreconditionsStillGate() {
        // Toggle ON changes nothing when summaries aren't configured or no
        // thread is loaded (the pre-existing behavior, kept).
        XCTAssertFalse(ReaderView.showsSummaryStrip(userEnabled: true,
                                                    summariesConfigured: false,
                                                    hasLoadedThread: true))
        XCTAssertFalse(ReaderView.showsSummaryStrip(userEnabled: true,
                                                    summariesConfigured: true,
                                                    hasLoadedThread: false))
    }

    func testStorageKeyIsPinned() {
        // Renaming the key would silently reset every user's preference —
        // change it only with a migration.
        XCTAssertEqual(ReaderView.showSummaryInReaderKey, "pmShowReaderSummary")
    }
}

import XCTest
@testable import Vireo

/// The Settings ▸ Appearance ▸ "Summary in message view" toggle's read path:
/// the pure visibility pin the reader's summary strip renders from, and the
/// storage key it persists under.
final class ReaderSummaryStripTests: XCTestCase {

    func testStripShowsOnlyWhenEverySignalAgrees() {
        XCTAssertTrue(ReaderView.showsSummaryStrip(userEnabled: true,
                                                   summariesConfigured: true,
                                                   hasLoadedThread: true,
                                                   suspectedSpam: false))
    }

    func testUserToggleAloneHidesTheStrip() {
        // The new Appearance setting: everything else ready, toggle OFF.
        XCTAssertFalse(ReaderView.showsSummaryStrip(userEnabled: false,
                                                    summariesConfigured: true,
                                                    hasLoadedThread: true,
                                                    suspectedSpam: false))
    }

    func testAssistantPreconditionsStillGate() {
        // Toggle ON changes nothing when summaries aren't configured or no
        // thread is loaded (the pre-existing behavior, kept).
        XCTAssertFalse(ReaderView.showsSummaryStrip(userEnabled: true,
                                                    summariesConfigured: false,
                                                    hasLoadedThread: true,
                                                    suspectedSpam: false))
        XCTAssertFalse(ReaderView.showsSummaryStrip(userEnabled: true,
                                                    summariesConfigured: true,
                                                    hasLoadedThread: false,
                                                    suspectedSpam: false))
    }

    func testUndecidedSuspectHidesTheStrip() {
        // The 0.0.63 posture: nothing summarizes — no strip, no "Summarizing…",
        // no summarize button — while a suspected-spam question is unanswered.
        XCTAssertFalse(ReaderView.showsSummaryStrip(userEnabled: true,
                                                    summariesConfigured: true,
                                                    hasLoadedThread: true,
                                                    suspectedSpam: true))
    }

    func testStorageKeyIsPinned() {
        // Renaming the key would silently reset every user's preference —
        // change it only with a migration.
        XCTAssertEqual(ReaderView.showSummaryInReaderKey, "pmShowReaderSummary")
    }

    // MARK: - summaryHeadline (0.0.76 — the collapsed strip's one-line text)

    func testHeadline_multiSentenceSummary_stopsAtFirstSentence() {
        XCTAssertEqual(
            ReaderView.summaryHeadline("Jane confirmed the Friday deadline. She also asked for the deck by Thursday."),
            "Jane confirmed the Friday deadline.")
    }

    func testHeadline_singleSentence_returnsItWhole() {
        XCTAssertEqual(ReaderView.summaryHeadline("Jane confirmed the Friday deadline"),
                       "Jane confirmed the Friday deadline")
    }

    func testHeadline_trimsSurroundingWhitespace() {
        XCTAssertEqual(ReaderView.summaryHeadline("  Jane confirmed the deadline.  "),
                       "Jane confirmed the deadline.")
    }

    func testHeadline_questionAndExclamationAlsoEndASentence() {
        XCTAssertEqual(ReaderView.summaryHeadline("Can we move the call? Jane is out Friday."),
                       "Can we move the call?")
        XCTAssertEqual(ReaderView.summaryHeadline("The deal closed! Everyone's thrilled about it."),
                       "The deal closed!")
    }

    func testHeadline_abbreviationPeriodWithNoTrailingSpace_doesNotSplit() {
        // A period with no following whitespace (e.g. mid-sentence "3.5") isn't
        // treated as a sentence end — only "terminator + space/end" counts.
        XCTAssertEqual(ReaderView.summaryHeadline("Budget moved to $3.5M this quarter."),
                       "Budget moved to $3.5M this quarter.")
    }
}

import XCTest
@testable import Vireo

/// Tests for `ListPreviewResolver` — which of the two preview sources (the
/// assistant's summary, the message's opening characters) a list row shows.
///
/// The bug this codifies: in summary mode a row with no summary rendered a TALL
/// row with an empty second line, and the vast majority of a real mailbox has no
/// summary — mail past `assistantBacklogCap` is watermarked reviewed without ever
/// being scanned, so it never earns one.
final class ListPreviewResolverTests: XCTestCase {

    // MARK: - Summary mode (the fallback)

    func test_summaryWins_whenPresent() {
        XCTAssertEqual(ListPreviewResolver.line(summary: "Lunch Saturday",
                                                snippet: "Hi Matt, just checking…",
                                                bodyPreferred: false),
                       "Lunch Saturday")
    }

    func test_fallsBackToSnippet_whenNoSummary() {
        XCTAssertEqual(ListPreviewResolver.line(summary: "", snippet: "Hi Matt, just checking…",
                                                bodyPreferred: false),
                       "Hi Matt, just checking…")
    }

    /// The row never summarized AND the snippet hasn't been fetched yet: empty
    /// line (the row renders no preview text rather than a placeholder).
    func test_emptyWhenNeitherSourceHasText() {
        XCTAssertEqual(ListPreviewResolver.line(summary: "", snippet: nil, bodyPreferred: false), "")
    }

    /// An errored/abstained verdict carries a pill but no summary text — it must
    /// still get a readable line, not a blank one beside its pill.
    func test_verdictWithoutSummaryStillGetsALine() {
        XCTAssertEqual(ListPreviewResolver.line(summary: "", snippet: "Your package shipped",
                                                bodyPreferred: false),
                       "Your package shipped")
    }

    // MARK: - Body-preview mode (the setting)

    func test_bodyModeReplacesTheSummary() {
        XCTAssertEqual(ListPreviewResolver.line(summary: "Lunch Saturday",
                                                snippet: "Hi Matt, just checking…",
                                                bodyPreferred: true),
                       "Hi Matt, just checking…")
    }

    /// Body mode shows NOTHING until the snippet lands — falling back to the
    /// summary would flash AI text on a row the user asked to show raw body text,
    /// then swap it out when the fetch returns.
    func test_bodyModeShowsNothingRatherThanFlashingTheSummary() {
        XCTAssertEqual(ListPreviewResolver.line(summary: "Lunch Saturday", snippet: nil,
                                                bodyPreferred: true),
                       "")
    }

    // MARK: - What gets fetched

    func test_summaryMode_onlyUnsummarizedRowsFetchSnippets() {
        XCTAssertFalse(ListPreviewResolver.needsSnippet(summary: "Lunch Saturday", bodyPreferred: false))
        XCTAssertTrue(ListPreviewResolver.needsSnippet(summary: "", bodyPreferred: false))
        XCTAssertTrue(ListPreviewResolver.needsSnippet(summary: nil, bodyPreferred: false))
    }

    func test_bodyMode_everyRowFetchesASnippet() {
        // Even a summarized row: body mode never shows the summary, so the snippet
        // is the only text it can render.
        XCTAssertTrue(ListPreviewResolver.needsSnippet(summary: "Lunch Saturday", bodyPreferred: true))
        XCTAssertTrue(ListPreviewResolver.needsSnippet(summary: nil, bodyPreferred: true))
    }
}

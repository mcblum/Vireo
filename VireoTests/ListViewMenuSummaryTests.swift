import XCTest
@testable import Vireo

/// The View menu chip's words and active state — the only on-screen signal
/// that a quick filter is narrowing the list now that the pills are gone.
final class ListViewMenuSummaryTests: XCTestCase {
    func testIdleChipSaysView() {
        XCTAssertEqual(ListViewMenuSummary.title(filters: [], newestFirst: true), "View")
        XCTAssertFalse(ListViewMenuSummary.isActive(filters: []))
    }

    func testOldestFirstIsNamedButNotActive() {
        XCTAssertEqual(ListViewMenuSummary.title(filters: [], newestFirst: false), "Oldest First")
        XCTAssertFalse(ListViewMenuSummary.isActive(filters: []))
    }

    func testOneFilterIsNamedAndActive() {
        XCTAssertEqual(ListViewMenuSummary.title(filters: [.unread], newestFirst: true), "Unread")
        XCTAssertTrue(ListViewMenuSummary.isActive(filters: [.unread]))
    }

    func testTwoFiltersAreNamedInCanonicalOrder() {
        // Set order is arbitrary; the title must follow ListFilter.allCases.
        XCTAssertEqual(ListViewMenuSummary.title(filters: [.flagged, .unread], newestFirst: true),
                       "Unread · Flagged")
        XCTAssertEqual(ListViewMenuSummary.title(filters: [.threads, .attachments], newestFirst: true),
                       "Attachments · Multi-message")
    }

    func testThreeOrMoreFiltersCollapseToACount() {
        XCTAssertEqual(ListViewMenuSummary.title(filters: [.unread, .flagged, .attachments], newestFirst: true),
                       "3 Filters")
        XCTAssertEqual(ListViewMenuSummary.title(filters: Set(ListFilter.allCases), newestFirst: false),
                       "4 Filters")
    }

    func testActiveFiltersWinOverTheSortName() {
        XCTAssertEqual(ListViewMenuSummary.title(filters: [.flagged], newestFirst: false), "Flagged")
    }

    func testHelpListsEveryFilterEvenWhenTheTitleIsACount() {
        let help = ListViewMenuSummary.help(filters: Set(ListFilter.allCases), newestFirst: true)
        XCTAssertEqual(help, "Showing only Unread + Flagged + Attachments + Multiple-message threads · sorted newest first")
    }

    func testIdleHelpNamesTheSort() {
        XCTAssertEqual(ListViewMenuSummary.help(filters: [], newestFirst: false),
                       "Filter and sort this list (sorted oldest first)")
    }

    func testCompactTitleIsIconOnlyWhenIdleAndTheCountWhenActive() {
        XCTAssertEqual(ListViewMenuSummary.compactTitle(filters: []), "")
        XCTAssertEqual(ListViewMenuSummary.compactTitle(filters: [.unread]), "1")
        XCTAssertEqual(ListViewMenuSummary.compactTitle(filters: [.unread, .threads]), "2")
    }

    /// "Threads" read as a grouping switch; it's a filter for conversations
    /// with more than one message. The chip keeps a short form.
    func testMultiMessageFilterIsNamedForWhatItFilters() {
        XCTAssertEqual(ListViewMenuSummary.title(filters: [.threads], newestFirst: true), "Multi-message")
        XCTAssertEqual(ListViewMenuSummary.help(filters: [.threads], newestFirst: false),
                       "Showing only Multiple-message threads · sorted oldest first")
        XCTAssertFalse(ListViewMenuSummary.title(filters: [.threads], newestFirst: true).contains("Threads"))
    }
}

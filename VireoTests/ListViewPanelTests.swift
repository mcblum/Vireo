import XCTest
@testable import Vireo

/// The list header's View panel (2026-10-02): rows, active state, Clear
/// visibility and what a pick does. Active rows show a ✓ in the fixed check
/// column; the pink tint is only the hover/keyboard highlight, never a bar.
final class ListViewPanelTests: XCTestCase {

    private func items(_ sections: [MenuPanelSection], _ id: String) -> [MenuPanelItem] {
        sections.first { $0.id == id }?.items ?? []
    }

    func testTwoSectionsShowOnlyThenSortAndNoSyncRow() {
        let s = ListViewPanel.sections(filters: [], newestFirst: true)
        XCTAssertEqual(s.map(\.title), ["Show Only", "Sort"])
        XCTAssertEqual(items(s, "show").map(\.title), ["Unread", "Flagged", "Attachments", "Multiple-message threads"])
        XCTAssertEqual(items(s, "sort").map(\.title), ["Newest First", "Oldest First"])
        XCTAssertFalse(s.flatMap(\.items).contains { $0.title.localizedCaseInsensitiveContains("sync") })
    }

    func testEveryRowHasAnIconSoTheLeadingColumnLinesUp() {
        let s = ListViewPanel.sections(filters: [.unread], newestFirst: false)
        XCTAssertTrue(s.flatMap(\.items).allSatisfy { !$0.systemImage.isEmpty })
    }

    func testActiveFiltersAndCurrentSortAreActiveRows() {
        let s = ListViewPanel.sections(filters: [.flagged, .threads], newestFirst: false)
        let active = s.flatMap(\.items).filter(\.isActive).map(\.title)
        XCTAssertEqual(active, ["Flagged", "Multiple-message threads", "Oldest First"])
        XCTAssertTrue(s.flatMap(\.items).filter(\.isActive).allSatisfy(\.showsCheckmark))
        XCTAssertFalse(s.flatMap(\.items).filter { !$0.isActive }.contains(where: \.showsCheckmark))
    }

    func testFiltersCheckIndependently() {
        let none = items(ListViewPanel.sections(filters: [], newestFirst: true), "show")
        XCTAssertFalse(none.contains(where: \.showsCheckmark))
        let all = items(ListViewPanel.sections(filters: Set(ListFilter.allCases), newestFirst: true), "show")
        XCTAssertTrue(all.allSatisfy(\.showsCheckmark))
        let one = items(ListViewPanel.sections(filters: [.attachments], newestFirst: true), "show")
        XCTAssertEqual(one.filter(\.showsCheckmark).map(\.id), [ListViewPanel.filterID(.attachments)])
    }

    func testExactlyOneSortRowIsCheckedAndItIsTheCurrentSort() {
        let newest = items(ListViewPanel.sections(filters: [], newestFirst: true), "sort")
        XCTAssertEqual(newest.filter(\.showsCheckmark).map(\.id), [ListViewPanel.newestID])
        let oldest = items(ListViewPanel.sections(filters: [], newestFirst: false), "sort")
        XCTAssertEqual(oldest.filter(\.showsCheckmark).map(\.id), [ListViewPanel.oldestID])
    }

    /// Pink marks where the cursor is, not what is on: a checked row that
    /// isn't highlighted paints nothing, a highlighted row paints the
    /// accent tint, and no panel row ever draws the list's leading bar.
    func testHighlightIsTheBarlessAccentTintAndIndependentOfState() {
        XCTAssertEqual(MenuPanelItem.backgroundLevel(highlighted: true), .conversation)
        XCTAssertEqual(MenuPanelItem.backgroundLevel(highlighted: false), .none)
        XCTAssertGreaterThan(MenuPanelItem.backgroundLevel(highlighted: true).fillAlpha(emphasized: true), 0)
        for h in [true, false] {
            XCTAssertFalse(MenuPanelItem.backgroundLevel(highlighted: h).drawsEdgeBar)
        }
    }

    func testExactlyOneSortRowIsActive() {
        for newest in [true, false] {
            let sort = items(ListViewPanel.sections(filters: [], newestFirst: newest), "sort")
            XCTAssertEqual(sort.filter(\.isActive).count, 1)
        }
    }

    func testClearIsHiddenUntilAFilterIsOn() {
        XCTAssertNil(ListViewPanel.sections(filters: [], newestFirst: true)[0].accessory)
        let clear = ListViewPanel.sections(filters: [.unread], newestFirst: true)[0].accessory
        XCTAssertEqual(clear?.id, ListViewPanel.clearID)
        XCTAssertEqual(clear?.title, "Clear Filters")
    }

    func testIDsResolveToActions() {
        XCTAssertEqual(ListViewPanel.action(for: ListViewPanel.filterID(.attachments)), .toggle(.attachments))
        XCTAssertEqual(ListViewPanel.action(for: ListViewPanel.newestID), .sort(newestFirst: true))
        XCTAssertEqual(ListViewPanel.action(for: ListViewPanel.oldestID), .sort(newestFirst: false))
        XCTAssertEqual(ListViewPanel.action(for: ListViewPanel.clearID), .clearFilters)
        XCTAssertNil(ListViewPanel.action(for: "nope"))
    }

    func testEveryRenderedIDHasAnAction() {
        let s = ListViewPanel.sections(filters: [.unread], newestFirst: true)
        for id in MenuPanelNavigation.order(s) {
            XCTAssertNotNil(ListViewPanel.action(for: id), id)
        }
    }

    func testToggleAddsThenRemovesAndKeepsSort() {
        let on = ListViewPanel.apply(.toggle(.unread), filters: [.flagged], newestFirst: false)
        XCTAssertEqual(on.filters, [.flagged, .unread])
        XCTAssertFalse(on.newestFirst)
        let off = ListViewPanel.apply(.toggle(.unread), filters: on.filters, newestFirst: on.newestFirst)
        XCTAssertEqual(off.filters, [.flagged])
    }

    func testSortKeepsFiltersAndClearKeepsSort() {
        let sorted = ListViewPanel.apply(.sort(newestFirst: false), filters: [.threads], newestFirst: true)
        XCTAssertEqual(sorted.filters, [.threads])
        XCTAssertFalse(sorted.newestFirst)
        let cleared = ListViewPanel.apply(.clearFilters, filters: [.threads, .unread], newestFirst: false)
        XCTAssertEqual(cleared.filters, [])
        XCTAssertFalse(cleared.newestFirst)
    }

    /// The rename is words only: the row id and accessibility id stay pinned
    /// to the raw value, so UI tests and `action(for:)` don't move.
    func testMultiMessageRowKeepsItsStableIDs() {
        let row = items(ListViewPanel.sections(filters: [], newestFirst: true), "show")
            .first { $0.id == ListViewPanel.filterID(.threads) }
        XCTAssertEqual(row?.title, "Multiple-message threads")
        XCTAssertEqual(row?.accessibilityID, "list.viewMenu.threads")
        XCTAssertEqual(ListViewPanel.action(for: "filter.Threads"), .toggle(.threads))
    }

    func testFilterTitlesAndChipNames() {
        XCTAssertEqual(ListFilter.allCases.map(\.title),
                       ["Unread", "Flagged", "Attachments", "Multiple-message threads"])
        XCTAssertEqual(ListFilter.allCases.map(\.chipName),
                       ["Unread", "Flagged", "Attachments", "Multi-message"])
        XCTAssertNil(ListFilter.threads.queryTerm)   // client-side: not a notmuch term
    }
}

/// Keyboard highlight movement in a `MenuPanel` — wraps like a native menu.
final class MenuPanelNavigationTests: XCTestCase {
    private let order = ["a", "b", "c"]

    func testFirstDownLandsOnFirstAndFirstUpOnLast() {
        XCTAssertEqual(MenuPanelNavigation.move(from: nil, by: 1, in: order), "a")
        XCTAssertEqual(MenuPanelNavigation.move(from: nil, by: -1, in: order), "c")
    }

    func testStepsAndWraps() {
        XCTAssertEqual(MenuPanelNavigation.move(from: "a", by: 1, in: order), "b")
        XCTAssertEqual(MenuPanelNavigation.move(from: "c", by: 1, in: order), "a")
        XCTAssertEqual(MenuPanelNavigation.move(from: "a", by: -1, in: order), "c")
    }

    func testStaleHighlightRestartsFromTheEdge() {
        // e.g. "Clear Filters" was highlighted, picked, and vanished.
        XCTAssertEqual(MenuPanelNavigation.move(from: "gone", by: 1, in: order), "a")
        XCTAssertEqual(MenuPanelNavigation.move(from: "gone", by: -1, in: order), "c")
    }

    func testEmptyPanelHasNoHighlight() {
        XCTAssertNil(MenuPanelNavigation.move(from: nil, by: 1, in: []))
    }

    func testOrderPutsHeaderAccessoryBeforeItsRows() {
        let s = ListViewPanel.sections(filters: [.unread], newestFirst: true)
        XCTAssertEqual(MenuPanelNavigation.order(s), [
            ListViewPanel.clearID,
            "filter.Unread", "filter.Flagged", "filter.Attachments", "filter.Threads",
            ListViewPanel.newestID, ListViewPanel.oldestID,
        ])
        XCTAssertFalse(MenuPanelNavigation.order(ListViewPanel.sections(filters: [], newestFirst: true))
            .contains(ListViewPanel.clearID))
    }
}

/// A click on an open chip closes it; the click that dismissed the transient
/// popover must not reopen it.
final class MenuChipToggleTests: XCTestCase {
    func testOpensWhenClosedLongAgo() {
        XCTAssertTrue(MenuChipToggle.shouldOpen(presented: false, closedAt: .distantPast, now: Date()))
    }

    func testDoesNotOpenWhileOpen() {
        XCTAssertFalse(MenuChipToggle.shouldOpen(presented: true, closedAt: .distantPast, now: Date()))
    }

    func testDismissingClickDoesNotReopen() {
        let now = Date()
        XCTAssertFalse(MenuChipToggle.shouldOpen(presented: false, closedAt: now.addingTimeInterval(-0.05), now: now))
        XCTAssertTrue(MenuChipToggle.shouldOpen(presented: false, closedAt: now.addingTimeInterval(-1), now: now))
    }
}

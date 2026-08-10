import XCTest
@testable import Vireo

/// Coherence guards for the main window's small-display floors — the numbers
/// are only safe TOGETHER (a lower window min with the same column floors
/// would crush the reader; a lower list floor re-clips the compact header).
final class WindowFloorsTests: XCTestCase {

    func testWindowMinFitsTheCollapsedWorstCase() {
        // macOS 26's split view can't compress a live column, so below the
        // three-column fit the sidebar auto-collapses. The window floor must
        // then fit the remaining two columns at their WORST case — the list at
        // its 560 drag maximum plus the reader's room — or the overflow-clip
        // bug returns with the sidebar already gone.
        XCTAssertGreaterThanOrEqual(WindowFloors.windowMinWidth,
                                    560 + WindowFloors.readerRoom + WindowFloors.splitDividers)
    }

    func testWindowMinStillFitsAllThreeFloors() {
        // And with all three columns at their minimums the floor must fit too —
        // the auto-collapse threshold uses the LIVE widths, so three columns can
        // legitimately coexist right down to this sum.
        XCTAssertGreaterThanOrEqual(WindowFloors.windowMinWidth,
                                    WindowFloors.sidebar + WindowFloors.list
                                        + WindowFloors.readerRoom + WindowFloors.splitDividers)
    }

    func testListFloorFitsTheCompactHeader() {
        // The compact search bar's fixed chrome (magnifier + overflow button +
        // paddings + the refresh/compose siblings) is ~180pt around the field's
        // floor — the list column's minimum must fit it without clipping.
        XCTAssertGreaterThanOrEqual(WindowFloors.list,
                                    ListColumnLayout.searchFieldMinWidth + 180)
    }

    func testFloorsAreBelowTheCompactThreshold() {
        // At its minimum thickness the column must already be in compact mode —
        // otherwise the full header renders exactly where it can't fit.
        XCTAssertTrue(ListColumnLayout.isCompact(width: WindowFloors.list))
    }

    func testReaderFloorBelowReaderRoom() {
        // The reader's squeeze floor (inside the detail column, when the assistant panel is
        // open) is smaller than the window's comfortable reservation.
        XCTAssertLessThan(WindowFloors.readerFloor, WindowFloors.readerRoom)
    }

    func testWindowMinHeightFitsTheStackedFloors() {
        // Bottom reading-pane layout: at the window's height floor, the list
        // row's minimum + the reader row's room + the 1pt pane divider must
        // fit under the titlebar (~52pt) — otherwise the list-height clamp
        // (windowHeight - readerRoomHeight) drops below listPaneMin and the
        // drag bounds invert.
        XCTAssertGreaterThanOrEqual(WindowFloors.windowMinHeight,
                                    WindowFloors.listPaneMin + WindowFloors.readerRoomHeight + 1 + 52)
    }

    func testListPaneMinFitsTheListChrome() {
        // The stacked list row's fixed chrome: search bar (toolbarHeight) +
        // filter bar (~30) + footer (~40) + dividers, plus at least one row of
        // mail — below that the row is all chrome and no list.
        XCTAssertGreaterThanOrEqual(WindowFloors.listPaneMin, Theme.toolbarHeight + 30 + 40 + 3)
    }
}

import XCTest
@testable import Vireo

/// Coherence guards for the main window's small-display floors — the numbers
/// are only safe TOGETHER (a lower window min with the same column floors
/// would crush the reader; a lower list floor re-clips the compact header).
final class WindowFloorsTests: XCTestCase {

    func testWindowMinReservesAllThreePanes() {
        XCTAssertEqual(WindowFloors.windowMinWidth,
                       WindowFloors.sidebar + WindowFloors.list + WindowFloors.readerRoom)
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

    // The inspector-layout minimums are only safe because they sum, at the window
    // minimum, to EXACTLY the window's content-min for that inspector state — so no
    // minimum is ever unsatisfiable and none can force the window to grow off-screen.

    func testOpenWindowMinReservesAllPanesPlusInspector() {
        XCTAssertEqual(WindowFloors.windowMinWidthOpen,
                       WindowFloors.sidebar + WindowFloors.list
                       + WindowFloors.readerFloor + WindowFloors.inspectorMin)
    }

    func testNavContainerMinIsLeadingPlusReaderFloor() {
        XCTAssertEqual(WindowFloors.navContainerMin,
                       WindowFloors.leadingRegionMin + WindowFloors.readerFloor)
        XCTAssertEqual(WindowFloors.leadingRegionMin,
                       WindowFloors.sidebar + WindowFloors.list)
    }

    func testReaderFloorBelowReaderRoom() {
        // The hard squeeze floor is smaller than the window's comfortable reservation.
        XCTAssertLessThan(WindowFloors.readerFloor, WindowFloors.readerRoom)
    }
}

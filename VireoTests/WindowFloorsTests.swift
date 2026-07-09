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

    func testReaderFloorBelowReaderRoom() {
        // The reader's squeeze floor (inside the detail column, when the assistant panel is
        // open) is smaller than the window's comfortable reservation.
        XCTAssertLessThan(WindowFloors.readerFloor, WindowFloors.readerRoom)
    }
}

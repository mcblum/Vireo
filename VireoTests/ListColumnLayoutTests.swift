import XCTest
@testable import Vireo

/// The narrow-column threshold that folds the list header (search-bar overflow
/// menu + icon-only filter pills). Pure width → Bool; a wrong answer here means
/// a clipped search bar or a wrapped pill row on 13"-class displays.
final class ListColumnLayoutTests: XCTestCase {

    func testNarrowColumnIsCompact() {
        XCTAssertTrue(ListColumnLayout.isCompact(width: 280))
        XCTAssertTrue(ListColumnLayout.isCompact(width: 320))
        XCTAssertTrue(ListColumnLayout.isCompact(width: ListColumnLayout.compactWidth - 1))
    }

    func testThresholdAndWiderIsFullLayout() {
        XCTAssertFalse(ListColumnLayout.isCompact(width: ListColumnLayout.compactWidth))
        XCTAssertFalse(ListColumnLayout.isCompact(width: ListColumnLayout.compactWidth + 1))
        XCTAssertFalse(ListColumnLayout.isCompact(width: 1200))
    }

    func testUnmeasuredWidthNeverFlashesCompact() {
        // Before the first geometry pass the width reads 0 — the header must
        // render the full layout, not flash compact on launch.
        XCTAssertFalse(ListColumnLayout.isCompact(width: 0))
        XCTAssertFalse(ListColumnLayout.isCompact(width: -1))
    }

    func testFieldFloorFitsInsideACompactColumn() {
        // The compact bar's fixed chrome (icon + overflow button + paddings +
        // the refresh/compose siblings) is ~180pt; the field floor must leave
        // room inside the smallest column the split view allows (~300pt).
        XCTAssertLessThanOrEqual(ListColumnLayout.searchFieldMinWidth + 180, 320)
    }
}

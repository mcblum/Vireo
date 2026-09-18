import XCTest
import CoreGraphics
@testable import Vireo

/// Where the slash palette sits relative to the caret. Owner ruling,
/// 2026-09-18: below by default, above only when it will not fit below, and
/// never over the caret. It must also never escape the editor's visible area —
/// a caret scrolled out of view converts to a NEGATIVE y (the body can be far
/// taller than the viewport once a quoted original is in it), and the
/// unclamped version rode that negative offset up over the To and Subject rows.
final class SlashCommandPlacementTests: XCTestCase {

    private func y(caretTop: CGFloat, caretBottom: CGFloat,
                   menu: CGFloat, available: CGFloat) -> CGFloat {
        SlashCommandMenu.originY(caretMinY: caretTop, caretMaxY: caretBottom,
                                 menuHeight: menu, available: available)
    }

    func test_opensBelowTheCaret_theCommonCase() {
        // Matches a real measurement: caret (25, 18, 0, 18) in a 491pt viewport.
        XCTAssertEqual(y(caretTop: 18, caretBottom: 36, menu: 300, available: 491), 42)
    }

    func test_flipsAboveOnlyWhenItWillNotFitBelow() {
        // 400 + 6 + 300 > 491, so below is impossible; above is 400-6-300 = 94.
        XCTAssertEqual(y(caretTop: 400, caretBottom: 418, menu: 300, available: 491), 94)
    }

    func test_flippedPaletteClearsTheCaret() {
        let top = y(caretTop: 400, caretBottom: 418, menu: 300, available: 491)
        XCTAssertLessThanOrEqual(top + 300, 400, "its bottom edge must clear the caret's top")
    }

    func test_caretScrolledAboveTheViewport_neverRidesNegativeOffsetIntoTheHeader() {
        // The regression: a caret above the visible area reports negative y.
        // Placement must clamp to 0 rather than draw over the header fields.
        XCTAssertGreaterThanOrEqual(y(caretTop: -120, caretBottom: -102, menu: 300, available: 491), 0)
        XCTAssertGreaterThanOrEqual(y(caretTop: -900, caretBottom: -882, menu: 300, available: 491), 0)
    }

    func test_paletteTallerThanTheEditor_staysInViewAndBelowTheCaret() {
        let v = y(caretTop: 10, caretBottom: 28, menu: 900, available: 300)
        XCTAssertGreaterThanOrEqual(v, 0)
        XCTAssertLessThanOrEqual(v, 300)
    }

    func test_unknownViewport_fallsBackToBelow() {
        // Height not reported yet (first pass): below is the safe default.
        XCTAssertEqual(y(caretTop: 18, caretBottom: 36, menu: 300, available: 0), 42)
    }

    func test_exactFitBelowDoesNotFlip() {
        XCTAssertEqual(y(caretTop: 10, caretBottom: 20, menu: 465, available: 491), 26)
    }
}

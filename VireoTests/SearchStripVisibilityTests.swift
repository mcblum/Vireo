import XCTest
@testable import Vireo

/// Per-view collapse of the structured-query chip band (SearchChipsStrip).
/// Pure pins: the helper is the whole feature's logic — the view just passes
/// its `@AppStorage` string through.
final class SearchStripVisibilityTests: XCTestCase {

    // MARK: toggling

    func testTogglingCollapsesThenExpandsAgain() {
        // Arrange
        let start = ""

        // Act
        let hidden = SearchStripVisibility.toggling(start, view: "saved:receipts")
        let shown = SearchStripVisibility.toggling(hidden, view: "saved:receipts")

        // Assert
        XCTAssertTrue(SearchStripVisibility.isHidden(in: hidden, view: "saved:receipts"))
        XCTAssertFalse(SearchStripVisibility.isHidden(in: shown, view: "saved:receipts"))
    }

    func testViewsAreIndependent() {
        // Collapsing the band in one nest must not touch any other view.
        let raw = SearchStripVisibility.toggling("", view: "saved:receipts")
        XCTAssertTrue(SearchStripVisibility.isHidden(in: raw, view: "saved:receipts"))
        XCTAssertFalse(SearchStripVisibility.isHidden(in: raw, view: "inbox"))
        XCTAssertFalse(SearchStripVisibility.isHidden(in: raw, view: "saved:travel"))
    }

    func testNoSelectionIsNeverHiddenAndTogglesNothing() {
        // No sidebar selection = nothing to key on: default to visible, and a
        // toggle is a no-op rather than a write to a phantom key.
        let raw = SearchStripVisibility.toggling("", view: "inbox")
        XCTAssertFalse(SearchStripVisibility.isHidden(in: raw, view: nil))
        XCTAssertEqual(SearchStripVisibility.toggling(raw, view: nil), raw)
    }

    // MARK: storage format

    func testRoundTripSurvivesAwkwardViewIDs() {
        // View ids are free-form (saved searches, folder paths) — commas,
        // quotes, unicode all pass through the JSON encoding intact.
        let ids: Set<String> = ["saved:from:\"a, b\" and tag:x", "folder:Ω/漢字", "inbox"]
        let decoded = SearchStripVisibility.decode(SearchStripVisibility.encode(ids))
        XCTAssertEqual(decoded, ids)
    }

    func testEncodeIsDeterministic() {
        // Equal sets encode identically (sorted) — no churn in UserDefaults.
        let a = SearchStripVisibility.encode(["b", "a", "c"])
        let b = SearchStripVisibility.encode(["c", "b", "a"])
        XCTAssertEqual(a, b)
    }

    func testEmptyAndMalformedStorageDecodeToNothingHidden() {
        XCTAssertTrue(SearchStripVisibility.decode("").isEmpty)
        XCTAssertTrue(SearchStripVisibility.decode("not json").isEmpty)
        XCTAssertTrue(SearchStripVisibility.decode("{\"a\":1}").isEmpty)
        XCTAssertFalse(SearchStripVisibility.isHidden(in: "garbage", view: "inbox"))
    }
}

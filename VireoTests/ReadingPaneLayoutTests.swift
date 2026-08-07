import XCTest
@testable import Vireo

final class ReadingPaneLayoutTests: XCTestCase {

    func testRawValuesRoundTrip() {
        for layout in ReadingPaneLayout.allCases {
            XCTAssertEqual(ReadingPaneLayout.from(layout.rawValue), layout)
        }
    }

    func testUnknownOrLegacyRawFallsBackToRight() {
        // The stored string outlives releases — an unknown value must never
        // strand the user in a broken layout.
        XCTAssertEqual(ReadingPaneLayout.from(""), .right)
        XCTAssertEqual(ReadingPaneLayout.from("sideways"), .right)
    }

    func testStorageKeyIsStable() {
        // The persisted key is API — changing it silently resets every user's
        // layout choice.
        XCTAssertEqual(ReadingPaneLayout.storageKey, "pmReadingPaneLayout")
    }

    func testLabelsAreDistinctAndNonEmpty() {
        let labels = ReadingPaneLayout.allCases.map(\.label)
        XCTAssertEqual(Set(labels).count, labels.count)
        XCTAssertFalse(labels.contains(where: \.isEmpty))
    }

    func testDragFormulaGrowsTowardTheOrigin() {
        // `.width`: the panel sits RIGHT of the divider — dragging left
        // (coordinate shrinking) widens it.
        XCTAssertEqual(PaneResizeHandle.dragged(anchorValue: 360, anchorCoordinate: 700,
                                                coordinate: 660, dimension: .width), 400)
        // `.height`: the pane sits ABOVE the divider — AppKit's y grows upward,
        // so dragging down (coordinate shrinking) makes it taller.
        XCTAssertEqual(PaneResizeHandle.dragged(anchorValue: 300, anchorCoordinate: 400,
                                                coordinate: 430, dimension: .height), 270)
        // `.leadingWidth` mirrors: the column sits LEFT of the divider —
        // dragging right (coordinate growing) widens it.
        XCTAssertEqual(PaneResizeHandle.dragged(anchorValue: 180, anchorCoordinate: 200,
                                                coordinate: 240, dimension: .leadingWidth), 220)
    }
}

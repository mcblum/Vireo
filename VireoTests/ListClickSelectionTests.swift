import XCTest
@testable import Vireo

/// Pins the message list's click→selection rules (owner report 2026-07-23:
/// ⌘-click didn't reliably add a row, and ⇧-click ranged from the last-selected
/// row instead of a stable anchor).
final class ListClickSelectionTests: XCTestCase {

    private func resolve(click row: Int, command: Bool = false, shift: Bool = false,
                         current: IndexSet = [], anchor: Int? = nil,
                         selectable: @escaping (Int) -> Bool = { _ in true })
    -> ListClickSelection.Outcome {
        ListClickSelection.resolve(click: row, command: command, shift: shift,
                                   current: current, anchor: anchor, isSelectable: selectable)
    }

    // MARK: Plain click

    func testPlainClickReplacesSelectionAndAnchors() {
        let out = resolve(click: 3, current: IndexSet([0, 1, 2]), anchor: 0)
        XCTAssertEqual(out.selected, IndexSet([3]))
        XCTAssertEqual(out.anchor, 3)
    }

    // MARK: ⌘-click

    func testCommandClickAddsDistantRowToSelection() {
        // The reported bug: adding a row far from the current selection.
        let out = resolve(click: 9, command: true, current: IndexSet([1]), anchor: 1)
        XCTAssertEqual(out.selected, IndexSet([1, 9]))
    }

    func testCommandClickTogglesAnAlreadySelectedRowOff() {
        let out = resolve(click: 4, command: true, current: IndexSet([2, 4, 6]), anchor: 2)
        XCTAssertEqual(out.selected, IndexSet([2, 6]))
    }

    func testCommandClickCanEmptyTheSelection() {
        let out = resolve(click: 5, command: true, current: IndexSet([5]), anchor: 5)
        XCTAssertTrue(out.selected.isEmpty)
    }

    func testCommandClickMovesTheAnchorToTheClickedRow() {
        let out = resolve(click: 7, command: true, current: IndexSet([1]), anchor: 1)
        XCTAssertEqual(out.anchor, 7)
    }

    // MARK: ⇧-click

    func testShiftClickSelectsTheRangeFromTheAnchor() {
        // Owner's example: select 1, ⇧-click 4 → 1–4 (rows 0-indexed here).
        let out = resolve(click: 3, shift: true, current: IndexSet([0]), anchor: 0)
        XCTAssertEqual(out.selected, IndexSet(0...3))
    }

    func testSecondShiftClickStillRangesFromTheOriginalAnchor() {
        // …then ⇧-click 5 → 1–5, NOT 4–5. This is the regression: using the
        // last-selected row as the anchor collapsed the range to 3...4.
        let first = resolve(click: 3, shift: true, current: IndexSet([0]), anchor: 0)
        let second = resolve(click: 4, shift: true, current: first.selected, anchor: first.anchor)
        XCTAssertEqual(second.selected, IndexSet(0...4))
        XCTAssertEqual(second.anchor, 0)
    }

    func testShiftClickShrinksTheRangeWhenClickingBackTowardTheAnchor() {
        let out = resolve(click: 2, shift: true, current: IndexSet(0...5), anchor: 0)
        XCTAssertEqual(out.selected, IndexSet(0...2))
    }

    func testShiftClickAboveTheAnchorRangesUpward() {
        let out = resolve(click: 1, shift: true, current: IndexSet([6]), anchor: 6)
        XCTAssertEqual(out.selected, IndexSet(1...6))
        XCTAssertEqual(out.anchor, 6)
    }

    func testShiftClickWithoutAnAnchorFallsBackToTheTopOfTheSelection() {
        // Anchor lost (e.g. a rebuild dropped the row) but rows are highlighted:
        // the range still grows from what the user can see is selected.
        let out = resolve(click: 5, shift: true, current: IndexSet([2, 3]), anchor: nil)
        XCTAssertEqual(out.selected, IndexSet(2...5))
        XCTAssertEqual(out.anchor, 2)
    }

    func testShiftClickWithNothingSelectedActsLikeAPlainClick() {
        let out = resolve(click: 4, shift: true, current: [], anchor: nil)
        XCTAssertEqual(out.selected, IndexSet([4]))
        XCTAssertEqual(out.anchor, 4)
    }

    func testShiftRangeSkipsUnselectableSubMessageRows() {
        // Rows 2 and 3 are expanded sub-messages — they can't be selected, and
        // including them would make AppKit drop the whole range.
        let out = resolve(click: 5, shift: true, current: IndexSet([1]), anchor: 1,
                          selectable: { $0 != 2 && $0 != 3 })
        XCTAssertEqual(out.selected, IndexSet([1, 4, 5]))
    }

    // MARK: Which clicks the table swallows

    func testPlainClickIsNotClaimedSoNativeDragSelectStillRuns() {
        // Owner report 2026-07-23: claiming EVERY click stopped NSTableView's
        // mouse-tracking loop from starting, so dragging across rows selected
        // nothing. A plain click must reach AppKit — native selection agrees
        // with ours there, so letting it through costs nothing.
        XCTAssertFalse(ListClickSelection.claimsEvent(command: false, shift: false))
    }

    func testModifiedClicksAreClaimed() {
        // These are the two AppKit inverts if it gets to re-apply them.
        XCTAssertTrue(ListClickSelection.claimsEvent(command: true, shift: false))
        XCTAssertTrue(ListClickSelection.claimsEvent(command: false, shift: true))
        XCTAssertTrue(ListClickSelection.claimsEvent(command: true, shift: true))
    }

    // MARK: Sequences

    func testCommandThenShiftRangesFromTheCommandClickedRow() {
        // ⌘-click re-anchors, so the following ⇧-click ranges from it.
        let cmd = resolve(click: 6, command: true, current: IndexSet([1]), anchor: 1)
        let shift = resolve(click: 8, shift: true, current: cmd.selected, anchor: cmd.anchor)
        XCTAssertEqual(shift.selected, IndexSet(6...8))
    }

    func testPlainClickAfterARangeResetsToOneRow() {
        let range = resolve(click: 4, shift: true, current: IndexSet([0]), anchor: 0)
        let plain = resolve(click: 2, current: range.selected, anchor: range.anchor)
        XCTAssertEqual(plain.selected, IndexSet([2]))
        XCTAssertEqual(plain.anchor, 2)
    }
}

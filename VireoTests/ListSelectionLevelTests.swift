import XCTest
@testable import Vireo

/// Two selection levels in the message list: the selected CONVERSATION (parent
/// row + its expanded children) gets a subtle tint; the ACTIVE message gets the
/// accent edge bar + stronger fill. Exactly one row per selected thread is active.
final class ListSelectionLevelTests: XCTestCase {

    func testCollapsedSelectedThreadIsActive() {
        XCTAssertEqual(ListSelectionLevel.threadRow(isSelected: true, activeChildShown: false), .active)
    }

    func testSelectedThreadWithFocusedChildStepsBackToConversation() {
        XCTAssertEqual(ListSelectionLevel.threadRow(isSelected: true, activeChildShown: true), .conversation)
    }

    func testUnselectedThreadIsPlain() {
        XCTAssertEqual(ListSelectionLevel.threadRow(isSelected: false, activeChildShown: false), .none)
    }

    func testFocusedChildIsActive() {
        XCTAssertEqual(ListSelectionLevel.childRow(isFocused: true, threadSelected: true), .active)
    }

    func testSiblingChildrenOfSelectedThreadAreConversation() {
        XCTAssertEqual(ListSelectionLevel.childRow(isFocused: false, threadSelected: true), .conversation)
    }

    func testChildrenOfUnselectedThreadArePlain() {
        XCTAssertEqual(ListSelectionLevel.childRow(isFocused: false, threadSelected: false), .none)
    }

    func testShowAllRowJoinsTheConversationBlock() {
        XCTAssertEqual(ListSelectionLevel.showAllRow(threadSelected: true), .conversation)
        XCTAssertEqual(ListSelectionLevel.showAllRow(threadSelected: false), .none)
    }

    func testFillAlphas_activeIsStrongerThanConversation() {
        XCTAssertGreaterThan(ListSelectionLevel.active.fillAlpha(emphasized: false),
                             ListSelectionLevel.conversation.fillAlpha(emphasized: false))
        XCTAssertGreaterThan(ListSelectionLevel.active.fillAlpha(emphasized: true),
                             ListSelectionLevel.conversation.fillAlpha(emphasized: true))
        XCTAssertEqual(ListSelectionLevel.none.fillAlpha(emphasized: true), 0)
        XCTAssertTrue(ListSelectionLevel.active.drawsEdgeBar)
        XCTAssertFalse(ListSelectionLevel.conversation.drawsEdgeBar)
    }
}

/// The shared selection drawing's geometry — the list row view and the View
/// panel's active rows both paint through `ListSelectionLevel.paint`.
final class SelectionLevelPaintTests: XCTestCase {
    func testActiveBarIsFlushLeadingFullHeight() {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 26)
        XCTAssertEqual(ListSelectionLevel.active.edgeBarRect(in: bounds),
                       CGRect(x: 0, y: 0, width: Theme.selectionEdgeBarWidth, height: 26))
    }

    func testOnlyActiveHasABar() {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 26)
        XCTAssertNil(ListSelectionLevel.conversation.edgeBarRect(in: bounds))
        XCTAssertNil(ListSelectionLevel.none.edgeBarRect(in: bounds))
    }

    func testBarNeverWiderThanTheRow() {
        XCTAssertEqual(ListSelectionLevel.active.edgeBarRect(in: CGRect(x: 0, y: 0, width: 2, height: 10))?.width, 2)
    }
}

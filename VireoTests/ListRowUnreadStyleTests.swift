import XCTest
import SwiftUI
@testable import Vireo

/// The message-list read/unread visual policy (STYLEGUIDE ▸ Rows ▸ Thread row
/// anatomy): unread = bold sender + semibold subject + accent dot at full
/// strength; read = regular sender and subject, no dot, a small opacity step.
final class ListRowUnreadStyleTests: XCTestCase {

    func testUnreadIsBoldSenderSemiboldSubjectDotAndFullStrength() {
        let style = ListRowUnreadStyle.policy(isUnread: true)
        XCTAssertEqual(style, .unread)
        XCTAssertEqual(style.senderWeight, .bold)
        XCTAssertEqual(style.subjectWeight, .semibold)
        XCTAssertTrue(style.showsDot)
        XCTAssertEqual(style.textOpacity, 1.0)
    }

    func testReadIsRegularNoDotAndSteppedBack() {
        let style = ListRowUnreadStyle.policy(isUnread: false)
        XCTAssertEqual(style, .read)
        XCTAssertEqual(style.senderWeight, .regular)
        XCTAssertEqual(style.subjectWeight, .regular)
        XCTAssertFalse(style.showsDot)
        XCTAssertLessThan(style.textOpacity, 1.0)
    }

    /// Unread is never weight alone: the dot is a second cue on its own axis.
    func testUnreadDiffersFromReadOnWeightAndDot() {
        XCTAssertNotEqual(ListRowUnreadStyle.unread.senderWeight, ListRowUnreadStyle.read.senderWeight)
        XCTAssertNotEqual(ListRowUnreadStyle.unread.showsDot, ListRowUnreadStyle.read.showsDot)
    }

    /// The optimistic read overlay works by handing the row a `markedRead()`
    /// copy; the policy must follow it the instant it flips.
    func testOptimisticallyReadThreadUnbolds() {
        let unread = ThreadSummary(threadID: "t1", topMessageID: "m1", authors: "Ann",
                                   subject: "Hi", date: Date(timeIntervalSince1970: 0),
                                   dateRelative: "now", tags: ["inbox", "unread"],
                                   matched: 1, total: 2)
        XCTAssertEqual(ListRowUnreadStyle.policy(isUnread: unread.isUnread), .unread)
        XCTAssertEqual(ListRowUnreadStyle.policy(isUnread: unread.markedRead().isUnread), .read)
    }

    /// The step-back must be real — not a rounding no-op. Loosened to 0.05
    /// (0.0.76, read rows were too low-contrast): weight carries the
    /// distinction, opacity is only a real, non-zero nudge.
    func testReadOpacityIsNoticeablyBelowUnread() {
        XCTAssertGreaterThanOrEqual(ListRowUnreadStyle.unread.textOpacity
                                    - ListRowUnreadStyle.read.textOpacity, 0.05)
    }

    /// Never fully transparent — a read row must still be legible, just muted.
    func testReadStaysReasonablyLegible() {
        XCTAssertGreaterThanOrEqual(ListRowUnreadStyle.read.textOpacity, 0.85)
    }

    /// The selection edge bar (drawn from the row view's leading edge; the
    /// table has zero intercell spacing) must clear the unread dot's slot.
    func testSelectionBarClearsTheDotSlot() {
        XCTAssertGreaterThanOrEqual(Theme.listRowEdgePadding - Theme.selectionEdgeBarWidth, 2)
    }

    /// The dot slot is fixed width, so text starts at the same x read or unread.
    func testTextInsetIsTheFixedDotSlot() {
        XCTAssertEqual(Theme.listRowLeadingInset,
                       Theme.listRowEdgePadding + Theme.listRowDotWidth + Theme.listRowDotGap)
    }
}

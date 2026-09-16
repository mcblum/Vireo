import XCTest
import SwiftUI
@testable import Vireo

/// The message-list read/unread visual policy (STYLEGUIDE ▸ Rows, 0.0.76): a
/// design pass found unread hard to distinguish from screenshots alone. Pins
/// that unread stays full-weight/full-strength and read steps back on both
/// axes, without collapsing the two into indistinguishable text.
final class ListRowUnreadStyleTests: XCTestCase {

    func testUnreadIsSemiboldAndFullStrength() {
        let style = ListRowUnreadStyle.policy(isUnread: true)
        XCTAssertEqual(style, .unread)
        XCTAssertEqual(style.weight, .semibold)
        XCTAssertEqual(style.textOpacity, 1.0)
    }

    func testReadIsRegularAndSteppedBack() {
        let style = ListRowUnreadStyle.policy(isUnread: false)
        XCTAssertEqual(style, .read)
        XCTAssertEqual(style.weight, .regular)
        XCTAssertLessThan(style.textOpacity, 1.0)
    }

    /// The step-back must be real — not a rounding no-op that would leave read
    /// and unread visually identical. Loosened from 0.15 to 0.05 (0.0.76,
    /// Matt: read rows were too low-contrast to read comfortably) — the
    /// weight change now carries most of the distinction, so opacity only
    /// needs to be a real, non-zero nudge, not the primary signal.
    func testReadOpacityIsNoticeablyBelowUnread() {
        let unread = ListRowUnreadStyle.unread.textOpacity
        let read = ListRowUnreadStyle.read.textOpacity
        XCTAssertGreaterThanOrEqual(unread - read, 0.05)
    }

    /// Never fully transparent — a read row must still be legible, just muted.
    /// Raised from 0.5 alongside the 0.0.76 legibility fix (read is now 0.90).
    func testReadStaysReasonablyLegible() {
        XCTAssertGreaterThanOrEqual(ListRowUnreadStyle.read.textOpacity, 0.85)
    }
}

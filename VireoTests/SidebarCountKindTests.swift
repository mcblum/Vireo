import XCTest
@testable import Vireo

/// Sidebar row count tooltips (STYLEGUIDE ▸ Sidebar row counts, 0.0.76): a
/// design pass flagged that an isolated number beside a row has no obvious
/// meaning. Pins the default `.help()` text for each count kind.
final class SidebarCountKindTests: XCTestCase {

    func testUnreadDefaultHelp() {
        XCTAssertEqual(SidebarCountKind.unread.defaultHelp(count: 89), "89 unread")
    }

    func testTotalDefaultHelpPluralizes() {
        XCTAssertEqual(SidebarCountKind.total.defaultHelp(count: 89), "89 messages")
    }

    func testTotalDefaultHelpSingular() {
        XCTAssertEqual(SidebarCountKind.total.defaultHelp(count: 1), "1 message")
    }

    func testTotalDefaultHelpZeroStaysPlural() {
        // Never actually shown (SidebarRow only renders the badge for count >
        // 0), but the formatter itself should still read naturally if reused.
        XCTAssertEqual(SidebarCountKind.total.defaultHelp(count: 0), "0 messages")
    }

    func testUnreadAndTotalNeverReadTheSameForTheSameCount() {
        XCTAssertNotEqual(SidebarCountKind.unread.defaultHelp(count: 5),
                          SidebarCountKind.total.defaultHelp(count: 5))
    }

    // MARK: - Bold label rule (2026-10-02)

    func testUnreadCountAboveZeroBoldsTheLabel() {
        XCTAssertTrue(SidebarCountKind.unread.emphasizesLabel(count: 1))
        XCTAssertTrue(SidebarCountKind.unread.emphasizesLabel(count: 89))
    }

    func testNoUnreadMailKeepsTheRegularWeight() {
        XCTAssertFalse(SidebarCountKind.unread.emphasizesLabel(count: 0))
        XCTAssertFalse(SidebarCountKind.unread.emphasizesLabel(count: nil))
    }

    func testPresenceCountsNeverBold() {
        // Snoozed / Fallen / Scheduled / Reminders count what's waiting there,
        // read or not — bolding them would claim unread mail that isn't there.
        XCTAssertFalse(SidebarCountKind.total.emphasizesLabel(count: 12))
        XCTAssertFalse(SidebarCountKind.total.emphasizesLabel(count: 0))
    }
}

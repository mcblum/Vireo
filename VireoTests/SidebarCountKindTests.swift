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
}

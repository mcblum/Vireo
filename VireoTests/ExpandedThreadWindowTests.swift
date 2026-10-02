import XCTest
@testable import Vireo

/// An expanded thread lists its newest three messages plus a "Show all N
/// messages" row; that row widens the window to the whole thread. Threads of
/// three or fewer show everything with no extra row.
final class ExpandedThreadWindowTests: XCTestCase {

    private let ten = (1...10).map { "m\($0)" }   // newest first

    func testLongThreadShowsNewestThreePlusShowAll() {
        let w = ExpandedThreadWindow.window(ten, showingAll: false)
        XCTAssertEqual(w.children, ["m1", "m2", "m3"])
        XCTAssertEqual(w.showAllTotal, 10)
    }

    func testShowAllListsEverythingWithoutTheRow() {
        let w = ExpandedThreadWindow.window(ten, showingAll: true)
        XCTAssertEqual(w.children, ten)
        XCTAssertNil(w.showAllTotal)
    }

    func testThreeOrFewerShowAllAndNoRow() {
        for n in 0...3 {
            let ids = Array(ten.prefix(n))
            let w = ExpandedThreadWindow.window(ids, showingAll: false)
            XCTAssertEqual(w.children, ids, "n=\(n)")
            XCTAssertNil(w.showAllTotal, "n=\(n)")
        }
    }

    func testFourMessagesStillCompacts() {
        let w = ExpandedThreadWindow.window(Array(ten.prefix(4)), showingAll: false)
        XCTAssertEqual(w.children.count, 3)
        XCTAssertEqual(w.showAllTotal, 4)
    }

    func testLabel() {
        XCTAssertEqual(ExpandedThreadWindow.showAllLabel(total: 10), "Show all 10 messages")
    }
}

import XCTest
@testable import Vireo

/// The workbench's validation line: notmuch stderr → one readable sentence.
final class QueryWorkbenchTests: XCTestCase {

    func test_xapianParseError_stripsPlumbing() {
        let stderr = """
        notmuch count: A Xapian exception occurred parsing query: Syntax: <expression> AND <expression>
        Query string was: from:x and
        """
        XCTAssertEqual(QueryWorkbenchView.friendlyParseError(stderr),
                       "Syntax: <expression> AND <expression>")
    }

    func test_plainError_keepsFirstLine() {
        XCTAssertEqual(QueryWorkbenchView.friendlyParseError("something broke\nmore detail"),
                       "something broke")
    }

    func test_emptyStderr_fallsBackToGenericMessage() {
        XCTAssertEqual(QueryWorkbenchView.friendlyParseError("  \n"),
                       "notmuch can’t parse this query")
    }
}

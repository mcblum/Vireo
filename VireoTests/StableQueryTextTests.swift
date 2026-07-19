import XCTest
@testable import Vireo

/// `QueryBuilder.stableQueryText` — what the query layer may see of typed search
/// text. A trailing in-progress `field:` token must be held back (the list
/// keeps its last stable query while a token is composed); bare words and raw
/// syntax pass through.
final class StableQueryTextTests: XCTestCase {

    func test_bareWords_passThrough_liveNarrowingKeeps() {
        XCTAssertEqual(QueryBuilder.stableQueryText("sunfly"), "sunfly")
        XCTAssertEqual(QueryBuilder.stableQueryText("sunfly cargo"), "sunfly cargo")
        XCTAssertEqual(QueryBuilder.stableQueryText(""), "")
    }

    func test_trailingFieldToken_isHeldBack_untilComplete() {
        // Mid-composition: the token is dropped, earlier words stay.
        XCTAssertEqual(QueryBuilder.stableQueryText("from:"), "")
        XCTAssertEqual(QueryBuilder.stableQueryText("from:je"), "")
        XCTAssertEqual(QueryBuilder.stableQueryText("report from:je"), "report")
        XCTAssertEqual(QueryBuilder.stableQueryText("-from:je"), "")
        // A trailing space completes the token — it joins the query.
        XCTAssertEqual(QueryBuilder.stableQueryText("from:jess@x.com "), "from:jess@x.com ")
    }

    func test_rawSyntax_passesThroughUntouched() {
        // Stripping a token out of raw syntax could unbalance parens/quotes.
        XCTAssertEqual(QueryBuilder.stableQueryText("from:(a OR b)"), "from:(a OR b)")
        XCTAssertEqual(QueryBuilder.stableQueryText("tag:inbox and from:x"), "tag:inbox and from:x")
        XCTAssertEqual(QueryBuilder.stableQueryText("subject:/pat/"), "subject:/pat/")
    }
}

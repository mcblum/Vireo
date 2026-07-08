import XCTest
@testable import Vireo

/// `AppState.stableQueryText` — what the query layer may see of typed search
/// text. A trailing in-progress `field:` token must be held back (the list
/// keeps its last stable query while a token is composed); bare words and raw
/// syntax pass through.
final class StableQueryTextTests: XCTestCase {

    func test_bareWords_passThrough_liveNarrowingKeeps() {
        XCTAssertEqual(AppState.stableQueryText("sunfly"), "sunfly")
        XCTAssertEqual(AppState.stableQueryText("sunfly cargo"), "sunfly cargo")
        XCTAssertEqual(AppState.stableQueryText(""), "")
    }

    func test_trailingFieldToken_isHeldBack_untilComplete() {
        // Mid-composition: the token is dropped, earlier words stay.
        XCTAssertEqual(AppState.stableQueryText("from:"), "")
        XCTAssertEqual(AppState.stableQueryText("from:je"), "")
        XCTAssertEqual(AppState.stableQueryText("report from:je"), "report")
        XCTAssertEqual(AppState.stableQueryText("-from:je"), "")
        // A trailing space completes the token — it joins the query.
        XCTAssertEqual(AppState.stableQueryText("from:jess@x.com "), "from:jess@x.com ")
    }

    func test_rawSyntax_passesThroughUntouched() {
        // Stripping a token out of raw syntax could unbalance parens/quotes.
        XCTAssertEqual(AppState.stableQueryText("from:(a OR b)"), "from:(a OR b)")
        XCTAssertEqual(AppState.stableQueryText("tag:inbox and from:x"), "tag:inbox and from:x")
        XCTAssertEqual(AppState.stableQueryText("subject:/pat/"), "subject:/pat/")
    }
}

import XCTest
@testable import Vireo

/// Pure pins for the ⌘F find-in-message state machine (ReaderFindModel):
/// the wrap-around match stepping, the counter label, and the JS-literal
/// escaping that keeps user-typed queries from breaking the count script.
final class ReaderFindTests: XCTestCase {

    // MARK: - advanced(from:total:forward:) — wrap-around stepping

    func testForwardStepsThroughMatches() {
        XCTAssertEqual(ReaderFindModel.advanced(from: 1, total: 3, forward: true), 2)
        XCTAssertEqual(ReaderFindModel.advanced(from: 2, total: 3, forward: true), 3)
    }

    func testForwardWrapsFromLastToFirst() {
        XCTAssertEqual(ReaderFindModel.advanced(from: 3, total: 3, forward: true), 1)
    }

    func testBackwardStepsThroughMatches() {
        XCTAssertEqual(ReaderFindModel.advanced(from: 3, total: 3, forward: false), 2)
        XCTAssertEqual(ReaderFindModel.advanced(from: 2, total: 3, forward: false), 1)
    }

    func testBackwardWrapsFromFirstToLast() {
        XCTAssertEqual(ReaderFindModel.advanced(from: 1, total: 3, forward: false), 3)
    }

    func testStepFromNoCurrentMatchLandsOnAnEnd() {
        // No current match yet (0): forward finds the first, backward the last.
        XCTAssertEqual(ReaderFindModel.advanced(from: 0, total: 5, forward: true), 1)
        XCTAssertEqual(ReaderFindModel.advanced(from: 0, total: 5, forward: false), 5)
    }

    func testZeroTotalNeverProducesAnIndex() {
        XCTAssertEqual(ReaderFindModel.advanced(from: 0, total: 0, forward: true), 0)
        XCTAssertEqual(ReaderFindModel.advanced(from: 2, total: 0, forward: false), 0)
    }

    func testSingleMatchStaysPinned() {
        XCTAssertEqual(ReaderFindModel.advanced(from: 1, total: 1, forward: true), 1)
        XCTAssertEqual(ReaderFindModel.advanced(from: 1, total: 1, forward: false), 1)
    }

    // MARK: - counterText(current:total:)

    func testNoCounterBeforeAnythingIsSearched() {
        XCTAssertNil(ReaderFindModel.counterText(current: 0, total: nil))
    }

    func testZeroMatchesReadsNoMatches() {
        XCTAssertEqual(ReaderFindModel.counterText(current: 0, total: 0), "No matches")
    }

    func testCounterReadsCurrentOfTotal() {
        XCTAssertEqual(ReaderFindModel.counterText(current: 3, total: 17), "3 of 17")
        XCTAssertEqual(ReaderFindModel.counterText(current: 1, total: 1), "1 of 1")
    }

    // MARK: - jsStringLiteral(_:) — the count script's escaping

    func testPlainStringIsDoubleQuoted() {
        XCTAssertEqual(ReaderFindModel.jsStringLiteral("hello"), "\"hello\"")
    }

    func testQuotesAndBackslashesAreEscaped() {
        XCTAssertEqual(ReaderFindModel.jsStringLiteral("say \"hi\""), "\"say \\\"hi\\\"\"")
        XCTAssertEqual(ReaderFindModel.jsStringLiteral("back\\slash"), "\"back\\\\slash\"")
    }

    func testControlCharactersAreEscaped() {
        let literal = ReaderFindModel.jsStringLiteral("line\nbreak\ttab")
        XCTAssertFalse(literal.contains("\n"), "raw newline would break the JS source line")
        XCTAssertFalse(literal.contains("\t"))
        XCTAssertTrue(literal.contains("\\n"))
        XCTAssertTrue(literal.contains("\\t"))
    }

    func testEmptyStringStaysAValidLiteral() {
        XCTAssertEqual(ReaderFindModel.jsStringLiteral(""), "\"\"")
    }

    // MARK: - countScript(for:)

    func testCountScriptEmbedsTheEscapedQuery() {
        let script = ReaderFindModel.countScript(for: "needle \"q\"")
        XCTAssertTrue(script.contains("\"needle \\\"q\\\"\""))
        // A hostile query must not be able to close the literal and inject.
        XCTAssertFalse(script.contains("\"needle \"q\""))
    }

    func testCountScriptIsASelfInvokingExpression() {
        let script = ReaderFindModel.countScript(for: "x")
        XCTAssertTrue(script.hasPrefix("(function ()"))
        XCTAssertTrue(script.hasSuffix("})()"))
    }
}

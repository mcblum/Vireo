import XCTest
import SwiftUI
@testable import Vireo

/// Pure pins for the ⌘F find-in-thread state machine (ReaderFindModel): the
/// multi-block sequential stepping (past the last match of block N onto the
/// first of block N+1, wrapping at the thread's ends, ⇧Enter mirrored), the
/// thread-wide aggregate counter, and the JS-literal escaping that keeps
/// user-typed queries from breaking the count script. `counts` is the
/// per-rendered-block match counts in visual order (top block first); a
/// single-message render is the one-element case.
final class ReaderFindTests: XCTestCase {

    private func p(_ block: Int, _ match: Int) -> ReaderFindPosition {
        ReaderFindPosition(block: block, match: match)
    }

    // MARK: - firstPosition(counts:forward:) — where a fresh search lands

    func testFirstPositionForwardIsFirstMatchOfFirstNonEmptyBlock() {
        XCTAssertEqual(ReaderFindModel.firstPosition(counts: [2, 3], forward: true), p(0, 1))
        XCTAssertEqual(ReaderFindModel.firstPosition(counts: [0, 0, 3], forward: true), p(2, 1))
    }

    func testFirstPositionBackwardIsLastMatchOfLastNonEmptyBlock() {
        XCTAssertEqual(ReaderFindModel.firstPosition(counts: [2, 3], forward: false), p(1, 3))
        XCTAssertEqual(ReaderFindModel.firstPosition(counts: [4, 0, 0], forward: false), p(0, 4))
    }

    func testFirstPositionWithNoMatchesAnywhereIsNil() {
        XCTAssertNil(ReaderFindModel.firstPosition(counts: [], forward: true))
        XCTAssertNil(ReaderFindModel.firstPosition(counts: [0, 0], forward: true))
        XCTAssertNil(ReaderFindModel.firstPosition(counts: [0], forward: false))
    }

    // MARK: - stepped(from:counts:forward:) — single block (the unchanged
    // single-message behavior: sequential + wrap, mirroring WKFind's wraps)

    func testForwardStepsThroughASingleBlock() {
        XCTAssertEqual(ReaderFindModel.stepped(from: p(0, 1), counts: [3], forward: true), p(0, 2))
        XCTAssertEqual(ReaderFindModel.stepped(from: p(0, 2), counts: [3], forward: true), p(0, 3))
    }

    func testForwardWrapsFromLastToFirstInASingleBlock() {
        XCTAssertEqual(ReaderFindModel.stepped(from: p(0, 3), counts: [3], forward: true), p(0, 1))
    }

    func testBackwardStepsThroughASingleBlock() {
        XCTAssertEqual(ReaderFindModel.stepped(from: p(0, 3), counts: [3], forward: false), p(0, 2))
        XCTAssertEqual(ReaderFindModel.stepped(from: p(0, 2), counts: [3], forward: false), p(0, 1))
    }

    func testBackwardWrapsFromFirstToLastInASingleBlock() {
        XCTAssertEqual(ReaderFindModel.stepped(from: p(0, 1), counts: [3], forward: false), p(0, 3))
    }

    func testSingleMatchStaysPinned() {
        XCTAssertEqual(ReaderFindModel.stepped(from: p(0, 1), counts: [1], forward: true), p(0, 1))
        XCTAssertEqual(ReaderFindModel.stepped(from: p(0, 1), counts: [1], forward: false), p(0, 1))
    }

    // MARK: - stepped — crossing blocks (the thread-wide behavior)

    func testForwardPastABlocksLastMatchEntersTheNextBlock() {
        XCTAssertEqual(ReaderFindModel.stepped(from: p(0, 2), counts: [2, 3], forward: true), p(1, 1))
    }

    func testForwardSkipsBlocksWithoutMatches() {
        XCTAssertEqual(ReaderFindModel.stepped(from: p(0, 2), counts: [2, 0, 3], forward: true), p(2, 1))
    }

    func testForwardWrapsFromTheThreadsLastMatchToItsFirst() {
        XCTAssertEqual(ReaderFindModel.stepped(from: p(2, 3), counts: [2, 0, 3], forward: true), p(0, 1))
    }

    func testBackwardPastABlocksFirstMatchEntersThePreviousBlocksLast() {
        XCTAssertEqual(ReaderFindModel.stepped(from: p(2, 1), counts: [2, 0, 3], forward: false), p(0, 2))
    }

    func testBackwardWrapsFromTheThreadsFirstMatchToItsLast() {
        XCTAssertEqual(ReaderFindModel.stepped(from: p(0, 1), counts: [2, 0, 3], forward: false), p(2, 3))
    }

    // MARK: - stepped — entry and degenerate cases

    func testStepFromNoSelectionEntersAtTheAppropriateEnd() {
        XCTAssertEqual(ReaderFindModel.stepped(from: nil, counts: [0, 5], forward: true), p(1, 1))
        XCTAssertEqual(ReaderFindModel.stepped(from: nil, counts: [5, 0], forward: false), p(0, 5))
    }

    func testStepWithNoMatchesAnywhereIsNil() {
        XCTAssertNil(ReaderFindModel.stepped(from: nil, counts: [], forward: true))
        XCTAssertNil(ReaderFindModel.stepped(from: p(0, 2), counts: [0, 0], forward: false))
    }

    func testStepFromAStaleBlockIndexReEntersLikeAFreshSearch() {
        // The thread spliced under an open bar and the tracked block vanished —
        // stepping must land somewhere real, not crash or fabricate an index.
        XCTAssertEqual(ReaderFindModel.stepped(from: p(9, 1), counts: [2], forward: true), p(0, 1))
        XCTAssertEqual(ReaderFindModel.stepped(from: p(9, 1), counts: [2], forward: false), p(0, 2))
    }

    // MARK: - globalIndex(of:counts:) — the "7" in "7 of 23" spans the thread

    func testGlobalIndexAccumulatesEarlierBlocksCounts() {
        XCTAssertEqual(ReaderFindModel.globalIndex(of: p(0, 1), counts: [2, 0, 3]), 1)
        XCTAssertEqual(ReaderFindModel.globalIndex(of: p(0, 2), counts: [2, 0, 3]), 2)
        XCTAssertEqual(ReaderFindModel.globalIndex(of: p(2, 1), counts: [2, 0, 3]), 3)
        XCTAssertEqual(ReaderFindModel.globalIndex(of: p(2, 3), counts: [2, 0, 3]), 5)
    }

    func testGlobalIndexOfAStaleBlockIsZero() {
        XCTAssertEqual(ReaderFindModel.globalIndex(of: p(5, 1), counts: [2]), 0)
    }

    func testSteppingAcrossTheWholeThreadVisitsEveryGlobalIndexOnce() {
        // Walk forward from a fresh search across [2, 0, 3]: the global index
        // must read 1, 2, 3, 4, 5 and then wrap to 1 — the counter the bar
        // shows while Enter steps through the conversation.
        let counts = [2, 0, 3]
        var position = ReaderFindModel.firstPosition(counts: counts, forward: true)
        var seen: [Int] = []
        for _ in 0..<6 {
            seen.append(ReaderFindModel.globalIndex(of: position!, counts: counts))
            position = ReaderFindModel.stepped(from: position, counts: counts, forward: true)
        }
        XCTAssertEqual(seen, [1, 2, 3, 4, 5, 1])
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

    func testCounterAggregatesAcrossBlocks() {
        // "7 of 23" spans the thread: current is a global index, total the
        // sum of every rendered block's count.
        let counts = [10, 8, 5]
        let current = ReaderFindModel.globalIndex(of: p(1, 2), counts: counts)
        XCTAssertEqual(ReaderFindModel.counterText(current: current,
                                                   total: counts.reduce(0, +)), "12 of 23")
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

    // MARK: - countScript(for:) / selectionFractionScript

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

    func testSelectionFractionScriptIsASelfInvokingExpression() {
        // The reveal fraction (match position within its block) rides the same
        // host-initiated JS channel as the counter — same expression shape.
        let script = ReaderFindModel.selectionFractionScript
        XCTAssertTrue(script.hasPrefix("(function ()"))
        XCTAssertTrue(script.hasSuffix("})()"))
    }

    // MARK: - CSS Custom Highlight scripts (the visible-match paints)

    func testHighlightsSupportedReadsTheScanSentinel() {
        // -1 is the scan script's "CSS.highlights missing" sentinel (WebKit
        // < 17.2) → selection fallback; any real count means highlights work.
        XCTAssertFalse(ReaderFindModel.highlightsSupported(scanResult: -1))
        XCTAssertTrue(ReaderFindModel.highlightsSupported(scanResult: 0))
        XCTAssertTrue(ReaderFindModel.highlightsSupported(scanResult: 23))
    }

    func testScanScriptEmbedsTheEscapedQuery() {
        let script = ReaderFindModel.scanScript(for: "needle \"q\"")
        XCTAssertTrue(script.contains("\"needle \\\"q\\\"\""))
        // A hostile query must not be able to close the literal and inject.
        XCTAssertFalse(script.contains("\"needle \"q\""))
    }

    func testScanScriptIsASelfInvokingExpression() {
        let script = ReaderFindModel.scanScript(for: "x")
        XCTAssertTrue(script.hasPrefix("(function ()"))
        XCTAssertTrue(script.hasSuffix("})()"))
    }

    func testScanScriptFeatureDetectsAndRegistersBothHighlights() {
        let script = ReaderFindModel.scanScript(for: "x")
        // Feature-detect BEFORE any use — the -1 sentinel path.
        XCTAssertTrue(script.contains("typeof Highlight === 'undefined'"))
        XCTAssertTrue(script.contains("CSS.highlights"))
        XCTAssertTrue(script.contains("return -1"))
        // Fresh scan resets both paints, then registers the wash.
        XCTAssertTrue(script.contains("CSS.highlights.delete('\(ReaderFindModel.highlightName)')"))
        XCTAssertTrue(script.contains("CSS.highlights.delete('\(ReaderFindModel.activeHighlightName)')"))
        XCTAssertTrue(script.contains("CSS.highlights.set('\(ReaderFindModel.highlightName)'"))
    }

    func testActivateScriptEmbedsTheMatchIndexAndActiveName() {
        let script = ReaderFindModel.activateScript(match: 7)
        XCTAssertTrue(script.contains("var i = 7;"))
        XCTAssertTrue(script.contains("CSS.highlights.set('\(ReaderFindModel.activeHighlightName)'"))
        // Missing ranges (document changed) must report the honest sentinel.
        XCTAssertTrue(script.contains("return -1"))
        XCTAssertTrue(script.hasPrefix("(function ()"))
        XCTAssertTrue(script.hasSuffix("})()"))
    }

    func testDeactivateScriptDropsOnlyTheActivePaint() {
        // Blocks the stepper leaves KEEP their washes (thread-wide visible
        // matches) — only the active paint may be deleted here.
        let script = ReaderFindModel.deactivateScript
        XCTAssertTrue(script.contains("CSS.highlights.delete('\(ReaderFindModel.activeHighlightName)')"))
        XCTAssertFalse(script.contains("CSS.highlights.delete('\(ReaderFindModel.highlightName)')"))
    }

    func testClearScriptDropsBothPaintsAndTheStoredRanges() {
        let script = ReaderFindModel.clearScript
        XCTAssertTrue(script.contains("CSS.highlights.delete('\(ReaderFindModel.highlightName)')"))
        XCTAssertTrue(script.contains("CSS.highlights.delete('\(ReaderFindModel.activeHighlightName)')"))
        XCTAssertTrue(script.contains("window.__vireoFind = null"))
    }

    func testHighlightCSSStylesExactlyTheRegisteredNames() {
        // The ::highlight rules (MailWebView) and the JS registrations
        // (ReaderFindModel) must never drift apart — a renamed highlight
        // would silently paint nothing.
        XCTAssertTrue(MailWebView.findHighlightCSS
            .contains("::highlight(\(ReaderFindModel.highlightName))"))
        XCTAssertTrue(MailWebView.findHighlightCSS
            .contains("::highlight(\(ReaderFindModel.activeHighlightName))"))
    }

    func testFindColorVariablesCoverBothSchemesAndAllKeys() {
        // The CSS rules reference --find-wash / --find-active /
        // --find-active-ink; Theme must supply all three in both schemes
        // (Original mode injects the light set explicitly).
        for dark in [false, true] {
            let vars = Theme.findCSSVariables(dark: dark)
            XCTAssertNotNil(vars["--find-wash"])
            XCTAssertNotNil(vars["--find-active"])
            XCTAssertNotNil(vars["--find-active-ink"])
        }
        // And the reader's injected variable set carries them too.
        let readerVars = Theme.cssVariables(for: .light)
        XCTAssertNotNil(readerVars["--find-wash"])
        XCTAssertNotNil(readerVars["--find-active"])
    }
}

import XCTest
import SwiftUI
import WebKit
@testable import Vireo

/// Pure pins for the ⌘F find-in-thread state machine (ReaderFindModel): the
/// multi-block sequential stepping (past the last match of block N onto the
/// first of block N+1, wrapping at the thread's ends, ⇧Enter mirrored), the
/// thread-wide aggregate counter, the scan-reply parsing, and the JS-literal
/// escaping that keeps user-typed queries from breaking the scan script.
/// `counts` is the per-rendered-block match counts in visual order (top block
/// first); a single-message render is the one-element case.
///
/// These are the LOGIC pins. The painting behavior itself is verified against
/// REAL WebKit in `ReaderFindWebKitTests` — string pins alone shipped broken
/// paints three times (owner escalation 2026-07-20).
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

    // MARK: - stepped(from:counts:forward:) — single block (the one-target
    // case: sequential + wrap)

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

    // MARK: - parseScanResult — the scan's {count, painted} reply

    func testParseScanResultReadsTheReplyDictionary() {
        let parsed = ReaderFindModel.parseScanResult(["count": NSNumber(value: 7), "painted": true])
        XCTAssertEqual(parsed?.count, 7)
        XCTAssertEqual(parsed?.painted, true)
        // WebKit bridges JS booleans as NSNumber — both shapes must parse.
        let bridged = ReaderFindModel.parseScanResult(["count": NSNumber(value: 2), "painted": NSNumber(value: 0)])
        XCTAssertEqual(bridged?.count, 2)
        XCTAssertEqual(bridged?.painted, false)
    }

    func testParseScanResultRejectsGarbageAndClampsNegatives() {
        // nil / non-dictionary / missing keys = an evaluation error — the
        // caller treats the block as an honest zero (and the error is logged).
        XCTAssertNil(ReaderFindModel.parseScanResult(nil))
        XCTAssertNil(ReaderFindModel.parseScanResult(NSNumber(value: 3)))
        XCTAssertNil(ReaderFindModel.parseScanResult(["painted": true]))
        // A malformed negative count may never become a lying counter.
        let clamped = ReaderFindModel.parseScanResult(["count": NSNumber(value: -4), "painted": true])
        XCTAssertEqual(clamped?.count, 0)
    }

    // MARK: - Generation guard (owner repro 2026-07-20 16:08: stale async
    // scans repainted old queries — dispatched JS can't be cancelled)

    func testStaleReplyIsRecognizedAndNeverParsesAsAScan() {
        XCTAssertTrue(ReaderFindModel.isStaleReply(["stale": true, "gen": NSNumber(value: 3)]))
        XCTAssertTrue(ReaderFindModel.isStaleReply(["stale": NSNumber(value: 1)]))
        XCTAssertFalse(ReaderFindModel.isStaleReply(["count": NSNumber(value: 2), "painted": true]))
        XCTAssertFalse(ReaderFindModel.isStaleReply(nil))
        // A stale marker must never read as a real zero-count scan.
        XCTAssertNil(ReaderFindModel.parseScanResult(["stale": true, "count": NSNumber(value: 0), "painted": true]))
    }

    func testEveryFindScriptCarriesTheGenerationGuard() {
        // Each document no-ops any script older than the newest generation
        // it has executed — the ONLY defense that works where the race
        // happens (in the document; Swift cancellation can't recall JS).
        let scripts = [ReaderFindModel.scanScript(for: "x", generation: 41),
                       ReaderFindModel.activateScript(match: 0, generation: 41),
                       ReaderFindModel.deactivateScript(generation: 41),
                       ReaderFindModel.clearScript(generation: 41)]
        for script in scripts {
            XCTAssertTrue(script.contains("var gen = 41;"), "missing generation: \(script.prefix(60))…")
            XCTAssertTrue(script.contains("gen < window.__vireoFindGen"))
            XCTAssertTrue(script.contains("window.__vireoFindGen = gen;"))
        }
        // The scan replies a recognizable stale marker; the others reply -2.
        XCTAssertTrue(ReaderFindModel.scanScript(for: "x", generation: 41).contains("{ stale: true, gen: gen }"))
        XCTAssertTrue(ReaderFindModel.activateScript(match: 0, generation: 41).contains("return -2"))
    }

    func testStaleFractionIsDistinctFromRangesMissing() {
        // -1 = ranges gone (honest reset); staleFraction = superseded (quiet
        // abandon) — conflating them would reset live state on every race.
        XCTAssertEqual(ReaderFindModel.staleFraction, -2)
        XCTAssertNotEqual(ReaderFindModel.staleFraction, -1)
    }

    // MARK: - jsStringLiteral(_:) — the scan script's escaping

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

    // MARK: - Script shape pins (real behavior lives in ReaderFindWebKitTests)

    func testScanScriptEmbedsTheEscapedQuery() {
        let script = ReaderFindModel.scanScript(for: "needle \"q\"", generation: 1)
        XCTAssertTrue(script.contains("\"needle \\\"q\\\"\""))
        // A hostile query must not be able to close the literal and inject.
        XCTAssertFalse(script.contains("\"needle \"q\""))
    }

    func testScanScriptAlwaysCountsAndOnlyPaintsWhenTheAPIExists() {
        let script = ReaderFindModel.scanScript(for: "x", generation: 1)
        XCTAssertTrue(script.hasPrefix("(function ()"))
        XCTAssertTrue(script.hasSuffix("})()"))
        // Counting must not depend on the Highlight API (macOS 14.0/14.1
        // still count and step, unpainted) — and there is NO selection-
        // engine fallback to signal: the reply is always {count, painted}.
        XCTAssertTrue(script.contains("painted: api"))
        XCTAssertTrue(script.contains("typeof Highlight"))
        // A mid-load document or a thrown walk is an honest zero.
        XCTAssertTrue(script.contains("!document.body"))
        XCTAssertTrue(script.contains("catch"))
        // Fresh scan CLEARS both persistent paints by MUTATION, then adds
        // the wash ranges — never delete/recreate (WebKit leaves a deleted
        // highlight's pixels on screen; owner repro 2026-07-20 17:33).
        XCTAssertTrue(script.contains("washH().clear()"))
        XCTAssertTrue(script.contains("activeH().clear()"))
        XCTAssertTrue(script.contains("wash.add(ranges[k])"))
        XCTAssertTrue(script.contains("CSS.highlights.set('\(ReaderFindModel.highlightName)'"))
    }

    func testNoFindScriptEverDeletesAHighlightRegistration() {
        // CSS.highlights.delete() is the WebKit no-repaint path — deleted
        // highlights leave orphaned pixels on screen (17:33 repro). Every
        // paint change must be a MUTATION of the persistent registered
        // objects, never a registry removal.
        for script in [ReaderFindModel.scanScript(for: "x", generation: 1),
                       ReaderFindModel.activateScript(match: 0, generation: 1),
                       ReaderFindModel.deactivateScript(generation: 1),
                       ReaderFindModel.clearScript(generation: 1)] {
            XCTAssertFalse(script.contains("CSS.highlights.delete"),
                           "registry removal found in: \(script.prefix(60))…")
        }
    }

    func testNothingInTheFindScriptsEverTouchesTheSelection() {
        // The selection engine is DELETED (owner escalation 2026-07-20: it
        // caused every grey artifact). No find script may read or write the
        // document selection ever again — grey marks must be structurally
        // impossible.
        for script in [ReaderFindModel.scanScript(for: "x", generation: 1),
                       ReaderFindModel.activateScript(match: 0, generation: 1),
                       ReaderFindModel.deactivateScript(generation: 1),
                       ReaderFindModel.clearScript(generation: 1)] {
            XCTAssertFalse(script.contains("getSelection"), "selection access found in: \(script.prefix(60))…")
            XCTAssertFalse(script.contains("removeAllRanges"))
        }
    }

    func testActivateScriptEmbedsTheMatchIndexAndActiveName() {
        let script = ReaderFindModel.activateScript(match: 7, generation: 1)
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
        let script = ReaderFindModel.deactivateScript(generation: 1)
        XCTAssertTrue(script.contains("__vireoFindActiveH.clear()"))
        XCTAssertFalse(script.contains("__vireoFindWashH"), "the wash must survive a deactivate")
    }

    func testClearScriptDropsBothPaintsAndTheStoredRanges() {
        let script = ReaderFindModel.clearScript(generation: 1)
        XCTAssertTrue(script.contains("__vireoFindWashH.clear()"))
        XCTAssertTrue(script.contains("__vireoFindActiveH.clear()"))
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

    // MARK: - Dismissal clears everything (owner field report 2026-07-20:
    // washes survived closing the bar)

    /// Records every script a find routine issues to it, in order, without
    /// touching a real web process. Registered in place of live targets
    /// (the registry is parked first — the test host runs the real app).
    private final class RecordingWebView: WKWebView {
        var scripts: [String] = []
        /// What each evaluated script answers (default 0 — parseScanResult
        /// reads a bare number as an evaluation error → honest zero, which
        /// is fine for these paths). Resumes any awaiting continuation
        /// synchronously so cancelled tasks can't leak one.
        var reply: (String) -> NSNumber = { _ in NSNumber(value: 0) }
        override func evaluateJavaScript(_ javaScriptString: String,
                                         completionHandler: (@MainActor @Sendable (Any?, (any Error)?) -> Void)? = nil) {
            scripts.append(javaScriptString)
            let answer = reply(javaScriptString)
            if let completionHandler {
                MainActor.assumeIsolated { completionHandler(answer, nil) }
            }
        }
    }

    /// Park any live app-host registrations for the duration of the test
    /// and restore them on teardown, so the model's targets are exactly
    /// what the test registers.
    @MainActor
    private func withParkedRegistry() {
        let parked = ReaderFindModel.parkRegistrationsForTesting()
        addTeardownBlock { @MainActor in
            for (view, index) in parked { ReaderFindModel.register(view, at: index) }
        }
    }

    /// Both close affordances — Esc (the AppKit monitor + `.onExitCommand`
    /// belt) and the ✕ Done button — invoke exactly `ReaderFindModel.dismiss`,
    /// so pinning dismiss's landed state pins both: bar hidden, query
    /// dropped, counter gone, index zeroed.
    @MainActor
    func testDismissLandsTheFullyClearedState() {
        withParkedRegistry()
        let model = ReaderFindModel()
        model.activate()
        model.query = "needle"                    // engine runs (no targets → honest zero)
        XCTAssertEqual(model.totalMatches, 0)
        model.dismiss()
        XCTAssertFalse(model.isVisible)
        XCTAssertEqual(model.query, "")
        XCTAssertNil(model.totalMatches, "counter must clear with the bar")
        XCTAssertEqual(model.currentMatch, 0)
    }

    /// The write-back leak (owner field report): after a dismissal, the
    /// unmounting bar's TextField committed its stale text back through the
    /// binding — the query didSet re-ran the scan and repainted every wash
    /// with the bar closed. A closed bar must ignore the write and pin the
    /// query empty so the next ⌘F opens clean.
    @MainActor
    func testLateFieldWritebackAfterDismissalCannotRescan() {
        withParkedRegistry()
        let model = ReaderFindModel()
        model.activate()
        model.query = "needle"
        model.dismiss()
        model.query = "needle"                    // the stale end-editing writeback
        XCTAssertEqual(model.query, "", "a closed bar pins the query empty")
        XCTAssertNil(model.totalMatches, "no rescan may run while the bar is closed")
        XCTAssertEqual(model.currentMatch, 0)
        XCTAssertFalse(model.isVisible)
    }

    /// Dismissal must issue the clear script to EVERY registered block
    /// target — the washes live thread-wide, so clearing only the active
    /// block would leave every other block painted.
    @MainActor
    func testDismissIssuesClearScriptsToEveryRegisteredTarget() {
        withParkedRegistry()
        let blockA = RecordingWebView()
        let blockB = RecordingWebView()
        ReaderFindModel.register(blockA, at: 0)
        ReaderFindModel.register(blockB, at: 1)
        addTeardownBlock { @MainActor in
            ReaderFindModel.unregister(blockA)
            ReaderFindModel.unregister(blockB)
        }
        let model = ReaderFindModel()
        model.activate()
        model.query = "needle"
        model.dismiss()
        for (name, view) in [("top block", blockA), ("bottom block", blockB)] {
            XCTAssertTrue(view.scripts.contains { $0.contains("__vireoFindWashH") && $0.contains("__vireoFind = null") },
                          "\(name) never received the highlight clear script")
        }
    }
}

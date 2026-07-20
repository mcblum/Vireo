import XCTest
import SwiftUI
import WebKit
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

    func testEngineDecisionResolvesOnlyFromADefiniteProbe() {
        // 1 = highlight engine, 0 = selection fallback; anything else (the
        // probe failed to evaluate) stays unresolved — nothing may paint
        // under an unknown engine, the search is dropped and re-probed.
        XCTAssertEqual(ReaderFindModel.engineDecision(probe: 1), true)
        XCTAssertEqual(ReaderFindModel.engineDecision(probe: 0), false)
        XCTAssertNil(ReaderFindModel.engineDecision(probe: nil))
        XCTAssertNil(ReaderFindModel.engineDecision(probe: 7))
        XCTAssertNil(ReaderFindModel.engineDecision(probe: -1))
    }

    func testDetectScriptTouchesNoDOM() {
        // The probe must be safe against a mid-load document — a thrown scan
        // misread as "API missing" is how the selection engine's grey mark
        // ended up beside the amber paints. API detection only, no DOM.
        let script = ReaderFindModel.detectScript
        XCTAssertTrue(script.hasPrefix("(function ()"))
        XCTAssertTrue(script.hasSuffix("})()"))
        XCTAssertFalse(script.contains("document"), "detection must not touch the document")
        XCTAssertTrue(script.contains("typeof Highlight"))
        XCTAssertTrue(script.contains("CSS.highlights"))
    }

    func testScanScriptFailsHonestlyAndClearsTheSelectionChannel() {
        let script = ReaderFindModel.scanScript(for: "x")
        // Cross-engine hygiene: the highlight scan clears the selection
        // channel before painting, so no grey mark can sit beside the amber.
        XCTAssertTrue(script.contains("removeAllRanges"))
        // A mid-load document (no body) or a thrown walk is an honest zero —
        // never an engine signal.
        XCTAssertTrue(script.contains("!document.body"))
        XCTAssertTrue(script.contains("catch"))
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

    // MARK: - Dismissal clears everything (owner field report 2026-07-20:
    // washes survived closing the bar)

    /// Records every script a find routine issues to it, in order, without
    /// touching a real web process. Registered in place of live targets
    /// (the registry is parked first — the test host runs the real app).
    private final class RecordingWebView: WKWebView {
        var scripts: [String] = []
        /// Scripted per test: what each evaluated script answers (default 0,
        /// which the detection probe reads as "API unsupported" and count
        /// scripts read as "zero matches"). Resumes any awaiting
        /// continuation synchronously so cancelled tasks can't leak one.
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

    /// Spin the main actor until `condition` holds (the recorder resumes
    /// continuations synchronously, so a search task settles within a few
    /// yields) — bounded so a broken pipeline fails fast instead of hanging.
    @MainActor
    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { await Task.yield() }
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

    /// Both close affordances — Esc (`.onExitCommand`) and the ✕ Done
    /// button — invoke exactly `ReaderFindModel.dismiss` (ReaderFindBar
    /// wires them to the same method), so pinning dismiss's landed state
    /// pins both: bar hidden, query dropped, counter gone, index zeroed.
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

    /// THE leak (owner field report): after a dismissal, the unmounting
    /// bar's TextField committed its stale text back through the binding —
    /// the query didSet re-ran the scan and repainted every wash with the
    /// bar closed. A closed bar must ignore the write and pin the query
    /// empty so the next ⌘F opens clean.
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

    /// Dismissal must issue the clear scripts to EVERY registered block
    /// target — the washes live thread-wide, so clearing only the active
    /// block would leave every other block painted.
    /// Park the app host's live registrations AND the process-wide engine
    /// cache (a recorder's probe answer must not leak into other tests or
    /// the host app's own find).
    @MainActor
    private func withCleanFindWorld() {
        withParkedRegistry()
        ReaderFindModel.resetHighlightSupportForTesting()
        addTeardownBlock { @MainActor in ReaderFindModel.resetHighlightSupportForTesting() }
    }

    @MainActor
    func testDismissIssuesClearScriptsToEveryRegisteredTarget() {
        withCleanFindWorld()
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
            XCTAssertTrue(view.scripts.contains(ReaderFindModel.clearScript),
                          "\(name) never received the highlight clear script")
            XCTAssertTrue(view.scripts.contains { $0.contains("removeAllRanges") },
                          "\(name) never received the selection clear")
        }
    }

    // MARK: - Engine detection (owner screenshot 2026-07-20: amber "Ramona"
    // AND a grey "ra" — both engines' marks at once)

    /// The engine mode must be a settled fact BEFORE anything paints: the
    /// very first script a search issues is the DOM-free detection probe,
    /// and only then does the (now mode-correct) scan run. Lazy detection
    /// off the first scan's result is what let early find-as-you-type
    /// keystrokes paint through the wrong engine.
    @MainActor
    func testDetectionProbeResolvesBeforeAnythingPaints() async {
        withCleanFindWorld()
        let block = RecordingWebView()
        block.reply = { $0 == ReaderFindModel.detectScript ? NSNumber(value: 1) : NSNumber(value: 0) }
        ReaderFindModel.register(block, at: 0)
        addTeardownBlock { @MainActor in ReaderFindModel.unregister(block) }
        let model = ReaderFindModel()
        model.activate()
        model.query = "needle"
        await settle { block.scripts.count >= 2 }
        XCTAssertEqual(block.scripts.first, ReaderFindModel.detectScript,
                       "the engine probe must be the FIRST script — before any paint")
        XCTAssertTrue(block.scripts.contains(ReaderFindModel.scanScript(for: "needle")),
                      "a supported probe must route the search to the highlight engine")
        XCTAssertFalse(block.scripts.contains(ReaderFindModel.countScript(for: "needle")),
                       "the selection engine's counter must not run in highlight mode")
    }

    /// Cross-engine clearing, fallback direction: when the probe reports
    /// the API missing, every fallback search first drops the highlight
    /// channel in each block, THEN counts/steps — so highlight residue can
    /// never sit beside the selection's mark (and vice versa: the highlight
    /// scan clears the selection channel in-script, pinned above).
    @MainActor
    func testFallbackSearchClearsTheHighlightChannelFirst() async {
        withCleanFindWorld()
        let block = RecordingWebView()   // default reply 0 → probe: unsupported
        ReaderFindModel.register(block, at: 0)
        addTeardownBlock { @MainActor in ReaderFindModel.unregister(block) }
        let model = ReaderFindModel()
        model.activate()
        model.query = "needle"
        await settle { block.scripts.contains(ReaderFindModel.countScript(for: "needle")) }
        XCTAssertEqual(block.scripts.first, ReaderFindModel.detectScript)
        let clearIndex = block.scripts.firstIndex(of: ReaderFindModel.clearScript)
        let countIndex = block.scripts.firstIndex(of: ReaderFindModel.countScript(for: "needle"))
        XCTAssertNotNil(clearIndex, "fallback search must clear the highlight channel")
        XCTAssertNotNil(countIndex)
        if let clearIndex, let countIndex {
            XCTAssertLessThan(clearIndex, countIndex,
                              "the highlight clear must precede the fallback count")
        }
        XCTAssertFalse(block.scripts.contains(ReaderFindModel.scanScript(for: "needle")),
                       "the highlight engine must not run once the probe said unsupported")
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

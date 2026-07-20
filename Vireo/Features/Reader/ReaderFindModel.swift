import Foundation
import Combine
import WebKit

/// A position in the thread-wide match sequence: which rendered block
/// (0 = top of the conversation) and which match within it (1-based).
/// File-scope (not nested) so the `nonisolated` pure stepping logic can
/// build values without touching the model's main-actor isolation.
struct ReaderFindPosition: Equatable {
    var block: Int
    var match: Int
}

/// ⌘F find-in-message: the find bar's state machine + the per-block match
/// engine behind it. Its own ObservableObject (the SelectionModel pattern —
/// see "AppState stays spare"): the query churns per keystroke and the match
/// index per step, so only the bar (`ReaderFindBar`) observes this model and
/// re-renders — never ReaderView, never the window. AppState holds the
/// reference (`state.readerFind`) so the Edit ▸ Find menu commands and the
/// reader's dismissal hooks can reach it without observing.
///
/// Scope: find searches the reader's WHOLE RENDERED conversation (owner
/// ruling 2026-07-19: "when doing a find in a message but having a thread
/// selected, it should search the whole thread"). Every rendered message
/// block's web view registers as a target (ordered top → bottom); the count
/// aggregates across blocks ("7 of 23" spans the thread) and stepping runs
/// sequentially — past the last match of block N onto the first match of
/// block N+1, wrapping at the thread's ends. A single-message render is just
/// the one-target case. The conversation renders every block eagerly (a
/// plain VStack, never lazy), so today the counter covers the full thread;
/// if the conversation ever renders lazily, unrendered blocks won't register
/// and the counter will honestly cover only what's rendered (never a lying
/// count).
///
/// Match indication (owner feedback 2026-07-20: the selection-based
/// highlight was near-invisible — "I can't tell where the thing is!"):
/// matches paint through the **CSS Custom Highlight API** — one
/// host-initiated JS scan per block (the same sanctioned channel as the
/// height measurer; page JS stays disabled, and the API mutates NO DOM)
/// builds a StaticRange per match, registers them all as the `vireo-find`
/// highlight (amber wash over EVERY match, kept painted thread-wide), and
/// stepping moves the solid `vireo-find-active` highlight (priority above
/// the wash) onto the current match. Styling lives in
/// `MailWebView.findHighlightCSS`; colors in `Theme.findCSSVariables`.
/// The API shipped in WebKit 17.2 (macOS 14.2); a one-time DOM-free probe
/// resolves the engine mode BEFORE anything paints (`resolveHighlightSupport`
/// — never lazily off a scan result), and on older WebKit the model falls
/// back to the original `WKWebView.find` selection behavior (functional,
/// logged once). Every search structurally clears the OTHER engine's
/// channel, so the two marks can never mix.
@MainActor
final class ReaderFindModel: ObservableObject {

    // MARK: - Target registry

    /// One rendered block's registration: identity-keyed so a pooled web
    /// view re-registering just updates its position, weak so a released
    /// view never pins (same lifetime semantics as `MessagePrinter.target`).
    private struct Registration {
        let id: ObjectIdentifier
        var index: Int
        weak var view: WKWebView?
    }

    private static var registrations: [Registration] = []

    /// Register `view` as the find target rendering the block at `index`
    /// (0 = top of the reader's conversation; a single full-page render
    /// registers at 0). Called by `MailWebView` for the MAIN reader's views
    /// only — standalone message windows never register (⌘F drives the main
    /// window's reader, the Message-menu convention). In DEV_NO_WEBKIT
    /// dev-run builds no web view ever renders, so nothing registers and
    /// the find bar no-ops ("No matches") — same guard as ⌘P.
    static func register(_ view: WKWebView, at index: Int) {
        let id = ObjectIdentifier(view)
        if let existing = registrations.firstIndex(where: { $0.id == id }) {
            registrations[existing].index = index
        } else {
            registrations.append(Registration(id: id, index: index, view: view))
        }
        registrations.removeAll { $0.view == nil }
    }

    static func unregister(_ view: WKWebView) {
        let id = ObjectIdentifier(view)
        registrations.removeAll { $0.id == id || $0.view == nil }
    }

    /// TESTING seam (ReaderFindTests): `xcodebuild test` hosts the bundle
    /// inside the REAL running app, whose reader may have registered live
    /// web views here. A deterministic test parks them, registers its own
    /// recording views, and restores the parked set on teardown by
    /// re-`register`ing each pair.
    static func parkRegistrationsForTesting() -> [(view: WKWebView, index: Int)] {
        let parked = registrations.compactMap { r in r.view.map { (view: $0, index: r.index) } }
        registrations = []
        return parked
    }

    /// The live targets in visual order (top block first).
    private static var orderedTargets: [WKWebView] {
        registrations
            .compactMap { r in r.view.map { (index: r.index, view: $0) } }
            .sorted { $0.index < $1.index }
            .map(\.view)
    }

    // MARK: - Published state

    /// Whether the find bar is mounted in the reader.
    @Published private(set) var isVisible = false

    /// The live query. Every edit rescans and jumps to the first match
    /// (find-as-you-type); clearing it clears the counts and every paint.
    ///
    /// The engine only runs while the bar is visible. The bar's TextField
    /// can COMMIT ITS TEXT BACK through this binding while tearing down
    /// after a dismissal (the unmounting field's AppKit end-editing races
    /// the programmatic clear) — that late write used to re-run the scan
    /// and repaint every wash with the bar already closed (owner field
    /// report 2026-07-20: "highlights are NOT clearing"). A closed bar
    /// ignores the write and pins the query empty, so the next ⌘F opens
    /// clean. Pinned in ReaderFindTests.
    @Published var query = "" {
        didSet {
            guard query != oldValue else { return }
            guard isVisible else {
                if !query.isEmpty { query = "" }   // re-entrant set terminates: "" == ""
                return
            }
            search()
        }
    }

    /// Total matches across every rendered block. nil = nothing to count yet
    /// (empty query), so the bar shows no counter at all.
    @Published private(set) var totalMatches: Int?

    /// 1-based thread-wide index of the current match (0 = none).
    @Published private(set) var currentMatch = 0

    /// Bumped on every activation so the bar (re)focuses its field — ⌘F with
    /// the bar already open refocuses rather than toggling.
    @Published private(set) var focusToken = 0

    /// Scroll-to-reveal hook, set by the conversation view (NOT published —
    /// setting it must never re-render anything): called with the block
    /// position the active match landed in and the match's vertical fraction
    /// within that block (0 top … 1 bottom), so the conversation's scroller
    /// can bring the match on-screen. nil in the single-message view, where
    /// the full-page web view scrolls itself (the activate script does it).
    var revealBlock: ((Int, CGFloat) -> Void)?

    /// Per-block match counts from the last search, in block order.
    private var blockCounts: [Int] = []
    /// The selected match, tracked model-side so stepping knows when to
    /// cross into the next/previous block (a web view only knows its own
    /// document).
    private var position: ReaderFindPosition?

    /// Which engine painted the current results. `.cssHighlights` is the
    /// real fix (amber paints, independent of the text selection, so the
    /// match is obvious even while the find field holds focus);
    /// `.selection` is the WebKit < 17.2 (macOS 14.0/14.1) fallback — the
    /// original WKWebView.find behavior.
    private enum HighlightEngine { case cssHighlights, selection }
    private var engine: HighlightEngine = .cssHighlights

    /// Whether the CSS Custom Highlight API exists in THIS WebKit — a
    /// process-wide fact (a WebKit version, not a per-document property),
    /// resolved ONCE by the detection-only probe and cached forever. It
    /// deliberately does NOT resolve lazily off a real search's scan
    /// result: a scan against a mid-load document can error, and reading
    /// that error as "API missing" is exactly how find-as-you-type's first
    /// keystrokes fell through to the selection engine and left its grey
    /// mark sitting beside the amber paints (owner screenshot 2026-07-20).
    /// nil = not yet probed.
    private static var highlightSupport: Bool?

    /// TESTING seam: the cache is process-global state shared with the app
    /// host — deterministic tests reset it around themselves.
    static func resetHighlightSupportForTesting() { highlightSupport = nil }

    /// Resolve the engine mode BEFORE anything paints. The probe script
    /// touches no DOM, so it cannot throw on a mid-load document — it
    /// answers the API question and nothing else, in one ~ms round-trip on
    /// the first search of the process. nil = the probe itself failed to
    /// evaluate: stay unresolved — the caller drops that search (nothing
    /// may paint under an unknown engine) and the next keystroke retries.
    private static func resolveHighlightSupport(probing view: WKWebView) async -> Bool? {
        if let known = highlightSupport { return known }
        let probed: Int? = await withCheckedContinuation { continuation in
            view.evaluateJavaScript(detectScript) { result, _ in
                continuation.resume(returning: (result as? NSNumber)?.intValue)
            }
        }
        guard let decided = engineDecision(probe: probed) else { return nil }
        highlightSupport = decided
        if !decided { noteHighlightFallback() }
        return decided
    }

    /// Log the fallback once per process, not once per keystroke.
    private static var loggedFallback = false
    private static func noteHighlightFallback() {
        guard !loggedFallback else { return }
        loggedFallback = true
        DebugLog.log("find: CSS Custom Highlight API unavailable (WebKit < 17.2) — falling back to selection-based match indication", level: .warn)
    }

    private var searchTask: Task<Void, Never>?

    // MARK: - Intents

    func activate() {
        if !isVisible { isVisible = true }
        focusToken += 1
    }

    /// THE one close routine — every path that hides the bar funnels here:
    /// Esc (the field's `.onExitCommand`), the bar's ✕ Done button, and the
    /// reader's display-change hooks (new thread, mode flip, focus collapse,
    /// compose covering the reader) all invoke exactly this. Hides the bar,
    /// then wipes the match state and every paint in every registered
    /// target via `clearAllFindState` — directly, NOT via the query didSet
    /// (which is deliberately inert once the bar is closed; see `query`).
    /// Equality-guarded — a dismiss while already closed publishes nothing.
    func dismiss() {
        guard isVisible else { return }
        isVisible = false
        clearAllFindState()
    }

    func findNext() { step(forward: true) }
    func findPrevious() { step(forward: false) }

    /// The single clearing routine behind BOTH close shapes — the bar
    /// dismissed (`dismiss`) and the query emptied while the bar is open
    /// (`search`'s empty branch) — so no path can hide the bar or drop the
    /// counter with washes still painted: cancel any in-flight scan, pin
    /// the query empty, reset the match state, and issue the clear scripts
    /// to EVERY registered block target.
    private func clearAllFindState() {
        searchTask?.cancel()
        if !query.isEmpty { query = "" }   // didSet is inert here (bar closed) or
                                           // re-enters search()'s empty branch (bar
                                           // open), which lands back in this routine
                                           // with query already empty — terminates.
        totalMatches = nil
        currentMatch = 0
        blockCounts = []
        position = nil
        clearHighlights()
    }

    // MARK: - Engine

    /// Rescan every block and select the thread's first match for the
    /// current query (runs on every query edit). The engine mode (highlight
    /// vs selection fallback) is a resolved, process-wide fact BEFORE
    /// anything paints — see `resolveHighlightSupport`. In highlight mode
    /// one scan per block builds the ranges, paints the amber washes, and
    /// returns the count; in fallback mode each block is highlight-cleared
    /// first, then counted the innerText way. Serialized through
    /// `searchTask` so a stale scan can never land over a newer query's.
    private func search() {
        searchTask?.cancel()
        let q = query
        guard !q.isEmpty else {
            // The user emptied the field with the bar still open — same full
            // clear as a dismissal (the ONE routine; see clearAllFindState).
            clearAllFindState()
            return
        }
        let targets = Self.orderedTargets
        guard !targets.isEmpty else {
            totalMatches = 0   // no rendered document (DEV_NO_WEBKIT) — honest zero
            currentMatch = 0
            blockCounts = []
            position = nil
            return
        }
        searchTask = Task { [weak self] in
            // The engine mode is resolved ONCE per process, by the DOM-free
            // probe, BEFORE anything paints — never lazily off a scan result
            // and never mid-search, so the two engines' marks can't mix
            // (the "amber Ramona + grey ra" residue, owner 2026-07-20).
            // Unresolved probe → drop this search; the next keystroke retries.
            guard let supported = await Self.resolveHighlightSupport(probing: targets[0]),
                  !Task.isCancelled else { return }
            let mode: HighlightEngine = supported ? .cssHighlights : .selection
            var counts: [Int] = []
            for view in targets {
                switch mode {
                case .cssHighlights:
                    // The scan clears BOTH channels in-script (its own old
                    // paints AND the selection) before painting, and the
                    // result clamps to ≥ 0: after a positive detection a
                    // scan can only ever report a count — a mid-load or
                    // unreadable document reads as an honest zero, never as
                    // an engine flip.
                    counts.append(max(0, await Self.evaluateCount(Self.scanScript(for: q), in: view)))
                case .selection:
                    // Structural cross-clear: a fallback search first drops
                    // any highlight paints in this block, so highlight
                    // residue can never sit beside the selection's mark.
                    await Self.runScript(Self.clearScript, in: view)
                    counts.append(await Self.countMatches(of: q, in: view))
                }
                if Task.isCancelled { return }
            }
            guard let self, !Task.isCancelled, self.query == q else { return }
            self.engine = mode
            self.blockCounts = counts
            self.totalMatches = counts.reduce(0, +)
            guard let first = Self.firstPosition(counts: counts, forward: true) else {
                self.position = nil
                self.currentMatch = 0
                self.clearHighlights()
                return
            }
            switch mode {
            case .cssHighlights:
                // The scan already painted every wash; light up match #1.
                let fraction = await Self.activate(match: first.match - 1, in: targets[first.block])
                guard !Task.isCancelled, self.query == q else { return }
                guard fraction >= 0 else { self.honestReset(); return }
                self.position = first
                self.currentMatch = Self.globalIndex(of: first, counts: counts)
                self.reveal(block: first.block, fraction: fraction)
            case .selection:
                // Fallback: drop every block's stale selection, then select
                // match #1 from the top of its block.
                for view in targets { await Self.clearSelection(in: view) }
                let found = await Self.findStep(q, in: targets[first.block], forward: true)
                guard !Task.isCancelled, self.query == q else { return }
                guard found else { self.honestReset(); return }
                self.position = first
                self.currentMatch = Self.globalIndex(of: first, counts: counts)
                await self.revealSelection(first, in: targets)
            }
        }
    }

    /// Advance the active match to the next/previous one, crossing block
    /// boundaries sequentially and wrapping at the thread's ends.
    private func step(forward: Bool) {
        let q = query
        guard !q.isEmpty, let total = totalMatches, total > 0 else { return }
        let targets = Self.orderedTargets
        // Registration churned under an open bar (e.g. a sync spliced a new
        // reply into the thread) — rescan rather than stepping stale indices.
        guard targets.count == blockCounts.count else { search(); return }
        guard let next = Self.stepped(from: position, counts: blockCounts, forward: forward) else { return }
        let counts = blockCounts
        let current = position
        let mode = engine
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            switch mode {
            case .cssHighlights:
                // Every block KEEPS its amber washes (visible thread-wide
                // matches is the point) — only the solid active paint moves.
                // Crossing blocks: drop the active paint from the block the
                // stepper leaves, then light the destination's match.
                if let cur = current, cur.block != next.block,
                   targets.indices.contains(cur.block) {
                    await Self.deactivate(in: targets[cur.block])
                }
                let fraction = await Self.activate(match: next.match - 1, in: targets[next.block])
                guard let self, !Task.isCancelled, self.query == q else { return }
                guard fraction >= 0 else {
                    // The stored ranges are gone — the document changed under
                    // us (a display change normally dismisses the bar first).
                    // Honest empty state, never a made-up index.
                    self.honestReset()
                    return
                }
                self.position = next
                self.currentMatch = Self.globalIndex(of: next, counts: counts)
                self.reveal(block: next.block, fraction: fraction)
            case .selection:
                // Fallback stepping (WKWebView.find). Crossing blocks: clear
                // the selection the stepper leaves behind, then reset the
                // destination's so the find anchors at its edge — no
                // selection + wraps means a forward find lands on the
                // block's FIRST match and a backward find on its LAST.
                if current?.block != next.block {
                    if let cur = current, targets.indices.contains(cur.block) {
                        await Self.clearSelection(in: targets[cur.block])
                    }
                    await Self.clearSelection(in: targets[next.block])
                }
                let found = await Self.findStep(q, in: targets[next.block], forward: forward)
                guard let self, !Task.isCancelled, self.query == q else { return }
                guard found else {
                    // The document changed under us (the counts are an
                    // approximation of WebKit's matcher) — honest empty state.
                    self.honestReset()
                    return
                }
                self.position = next
                self.currentMatch = Self.globalIndex(of: next, counts: counts)
                await self.revealSelection(next, in: targets)
            }
        }
    }

    /// The counts no longer describe the rendered documents — show the honest
    /// empty state rather than a made-up index.
    private func honestReset() {
        totalMatches = 0
        currentMatch = 0
        blockCounts = []
        position = nil
    }

    /// Drop every find paint in every registered block: the custom
    /// highlights (both names + the stored ranges) AND the document
    /// selection (the fallback engine's channel) — covering whichever
    /// engine painted last.
    private func clearHighlights() {
        for view in Self.orderedTargets {
            view.evaluateJavaScript(Self.clearScript, completionHandler: nil)
            view.evaluateJavaScript("window.getSelection().removeAllRanges()", completionHandler: nil)
        }
    }

    /// Hand the active match's position to the conversation's scroller
    /// (no-op when `revealBlock` is unset — the single full-page view
    /// scrolls itself inside the activate script instead).
    private func reveal(block: Int, fraction: CGFloat) {
        revealBlock?(block, min(max(fraction, 0), 1))
    }

    /// Fallback-engine reveal: the match is the document selection, so ask
    /// the block where the selection sits, then scroll to it.
    private func revealSelection(_ p: ReaderFindPosition, in targets: [WKWebView]) async {
        guard revealBlock != nil, targets.indices.contains(p.block) else { return }
        let fraction = await Self.selectionFraction(in: targets[p.block])
        reveal(block: p.block, fraction: fraction)
    }

    // MARK: - WebKit calls (completion-handler forms on purpose)
    //
    // The async `evaluateJavaScript(_:)` overload traps when the script
    // evaluates to null/undefined (nil result + nil error crashes the bridge),
    // so these wrap the completion-handler forms explicitly.

    /// Run an Int-returning script; a non-numeric result (evaluation error)
    /// reads as 0 — an honest "nothing countable", NEVER an engine signal
    /// (engine detection has its own dedicated probe).
    private static func evaluateCount(_ script: String, in webView: WKWebView) async -> Int {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script) { result, _ in
                continuation.resume(returning: (result as? NSNumber)?.intValue ?? 0)
            }
        }
    }

    /// Run a script for its side effect, awaiting completion (result ignored).
    private static func runScript(_ script: String, in webView: WKWebView) async {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script) { _, _ in
                continuation.resume()
            }
        }
    }

    private static func countMatches(of query: String, in webView: WKWebView) async -> Int {
        await evaluateCount(countScript(for: query), in: webView)
    }

    /// Light the solid active highlight on the 0-based match `index` of this
    /// block's stored ranges and report the match's vertical fraction;
    /// -1 = the ranges are gone (document changed) or the API is missing.
    private static func activate(match index: Int, in webView: WKWebView) async -> CGFloat {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(activateScript(match: index)) { result, _ in
                continuation.resume(returning: CGFloat((result as? NSNumber)?.doubleValue ?? -1))
            }
        }
    }

    private static func deactivate(in webView: WKWebView) async {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(deactivateScript) { _, _ in
                continuation.resume()
            }
        }
    }

    private static func clearSelection(in webView: WKWebView) async {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript("window.getSelection().removeAllRanges(); 0") { _, _ in
                continuation.resume()
            }
        }
    }

    private static func findStep(_ query: String, in webView: WKWebView, forward: Bool) async -> Bool {
        let configuration = WKFindConfiguration()
        configuration.caseSensitive = false
        configuration.wraps = true
        configuration.backwards = !forward
        return await withCheckedContinuation { continuation in
            webView.find(query, configuration: configuration) { result in
                continuation.resume(returning: result.matchFound)
            }
        }
    }

    private static func selectionFraction(in webView: WKWebView) async -> CGFloat {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(selectionFractionScript) { result, _ in
                continuation.resume(returning: CGFloat((result as? NSNumber)?.doubleValue ?? 0))
            }
        }
    }

    // MARK: - Pure logic (test pins — ReaderFindTests)

    /// The registered highlight names — `MailWebView.findHighlightCSS`
    /// styles exactly these (the pairing is pinned in ReaderFindTests).
    nonisolated static let highlightName = "vireo-find"
    nonisolated static let activeHighlightName = "vireo-find-active"

    /// The detection probe's result → the engine decision: 1 = highlight
    /// engine, 0 = selection fallback, anything else (the probe failed to
    /// evaluate) = unresolved — drop the search and re-probe next time.
    /// Nothing may paint under an unresolved engine.
    nonisolated static func engineDecision(probe: Int?) -> Bool? {
        switch probe {
        case 1: return true
        case 0: return false
        default: return nil
        }
    }

    /// The detection-only probe: answers "does the CSS Custom Highlight API
    /// exist" and NOTHING else. Deliberately touches no DOM whatsoever, so
    /// it cannot throw against a mid-load document — a thrown scan misread
    /// as "API missing" is how the selection engine's grey mark ended up
    /// beside the amber paints (owner screenshot 2026-07-20).
    nonisolated static var detectScript: String {
        """
        (function () {
          return (typeof Highlight !== 'undefined' && window.CSS && CSS.highlights) ? 1 : 0;
        })()
        """
    }

    /// The thread's first match in stepping order: forward = match 1 of the
    /// first block with matches, backward = the last match of the last block
    /// with matches. nil when no block has any.
    nonisolated static func firstPosition(counts: [Int], forward: Bool) -> ReaderFindPosition? {
        if forward {
            guard let b = counts.firstIndex(where: { $0 > 0 }) else { return nil }
            return ReaderFindPosition(block: b, match: 1)
        }
        guard let b = counts.lastIndex(where: { $0 > 0 }) else { return nil }
        return ReaderFindPosition(block: b, match: counts[b])
    }

    /// The next position after stepping: sequential within a block, past a
    /// block's last match onto the next block with matches (skipping empty
    /// blocks), wrapping past the thread's ends — ⇧Enter mirrors in reverse.
    /// From nil (no selection yet) it enters at the appropriate end.
    nonisolated static func stepped(from position: ReaderFindPosition?,
                                    counts: [Int], forward: Bool) -> ReaderFindPosition? {
        guard counts.contains(where: { $0 > 0 }) else { return nil }
        guard let p = position, counts.indices.contains(p.block) else {
            return firstPosition(counts: counts, forward: forward)
        }
        if forward {
            if p.match < counts[p.block] {
                return ReaderFindPosition(block: p.block, match: p.match + 1)
            }
            var b = p.block
            for _ in counts.indices {
                b = (b + 1) % counts.count
                if counts[b] > 0 { return ReaderFindPosition(block: b, match: 1) }
            }
            return nil   // unreachable — guarded above
        }
        if p.match > 1 {
            return ReaderFindPosition(block: p.block, match: p.match - 1)
        }
        var b = p.block
        for _ in counts.indices {
            b = (b - 1 + counts.count) % counts.count
            if counts[b] > 0 { return ReaderFindPosition(block: b, match: counts[b]) }
        }
        return nil   // unreachable — guarded above
    }

    /// A position's 1-based thread-wide index — the "7" in "7 of 23".
    nonisolated static func globalIndex(of p: ReaderFindPosition, counts: [Int]) -> Int {
        guard counts.indices.contains(p.block) else { return 0 }
        return counts.prefix(p.block).reduce(0, +) + p.match
    }

    /// The bar's counter label: nil = no counter (nothing searched yet),
    /// "No matches", or "3 of 17" (thread-wide).
    nonisolated static func counterText(current: Int, total: Int?) -> String? {
        guard let total else { return nil }
        guard total > 0 else { return "No matches" }
        return "\(current) of \(total)"
    }

    /// A double-quoted, fully escaped JavaScript string literal — JSON string
    /// encoding IS valid JS string syntax, so encode a one-element array and
    /// strip the brackets. Keeps user-typed quotes/backslashes/newlines from
    /// breaking (or injecting into) the scan script.
    nonisolated static func jsStringLiteral(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [s]),
              let json = String(data: data, encoding: .utf8), json.count >= 2 else {
            return "\"\""
        }
        return String(json.dropFirst().dropLast())
    }

    // MARK: - Scripts (host-initiated JS — content JS stays disabled)

    /// ONE scan builds everything: walk the block's rendered text nodes
    /// (TreeWalker; style/script/title and `checkVisibility`-hidden subtrees
    /// excluded), find every case-insensitive match of the query — including
    /// matches spanning text-node boundaries (formatting spans split "hello"
    /// into "he"/"llo") — store their StaticRanges on the page, paint the
    /// amber wash highlight over ALL of them, and return the count. Returns
    /// -1 when the CSS Custom Highlight API is missing (WebKit < 17.2 /
    /// macOS < 14.2) so the model can fall back to selection-based find.
    /// The API registers ranges in `CSS.highlights` — NO DOM mutation.
    ///
    /// Match semantics — shared by the count and the highlights BY
    /// CONSTRUCTION (the same ranges drive both). Two documented
    /// approximations, the same drift class the old innerText counter had:
    /// runs of whitespace match literally (not collapsed as rendered), and
    /// adjacent blocks' text concatenates without a separator, so a query
    /// can in principle straddle a block boundary. Locale-sensitive
    /// lowercasing that changes string length (e.g. İ) can skew offsets —
    /// tolerated, rare.
    ///
    /// Failure semantics: -1 ONLY for the API genuinely missing (a belt —
    /// detection normally settles that before any scan runs; the caller
    /// clamps). A mid-load document (no body yet) or a walk that throws is
    /// an honest ZERO — never an engine signal. The script also clears the
    /// SELECTION channel before painting (structural cross-engine hygiene:
    /// no grey mark may sit beside the amber paints).
    nonisolated static func scanScript(for query: String) -> String {
        """
        (function () {
          if (typeof Highlight === 'undefined' || !window.CSS || !CSS.highlights) { return -1; }
          var q = \(jsStringLiteral(query)).toLowerCase();
          CSS.highlights.delete('\(activeHighlightName)');
          CSS.highlights.delete('\(highlightName)');
          window.__vireoFind = null;
          if (window.getSelection) { window.getSelection().removeAllRanges(); }
          if (!q || !document.body) { return 0; }
          try {
            var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
              acceptNode: function (node) {
                var p = node.parentElement;
                if (!p) { return NodeFilter.FILTER_REJECT; }
                var t = p.tagName;
                if (t === 'STYLE' || t === 'SCRIPT' || t === 'NOSCRIPT' || t === 'TITLE' || t === 'TEMPLATE') {
                  return NodeFilter.FILTER_REJECT;
                }
                if (p.checkVisibility && !p.checkVisibility()) { return NodeFilter.FILTER_REJECT; }
                return NodeFilter.FILTER_ACCEPT;
              }
            });
            var nodes = [], starts = [], text = '';
            var n;
            while ((n = walker.nextNode())) { nodes.push(n); starts.push(text.length); text += n.data; }
            var hay = text.toLowerCase();
            function place(off) {
              var lo = 0, hi = nodes.length - 1;
              while (lo < hi) { var mid = (lo + hi + 1) >> 1; if (starts[mid] <= off) { lo = mid; } else { hi = mid - 1; } }
              return { node: nodes[lo], offset: off - starts[lo] };
            }
            var ranges = [];
            var i = hay.indexOf(q);
            while (i !== -1) {
              var s = place(i), e = place(i + q.length - 1);
              ranges.push(new StaticRange({ startContainer: s.node, startOffset: s.offset,
                                            endContainer: e.node, endOffset: e.offset + 1 }));
              i = hay.indexOf(q, i + q.length);
            }
            window.__vireoFind = ranges;
            if (ranges.length) {
              var wash = new Highlight();
              for (var k = 0; k < ranges.length; k++) { wash.add(ranges[k]); }
              CSS.highlights.set('\(highlightName)', wash);
            }
            return ranges.length;
          } catch (err) {
            return 0;
          }
        })()
        """
    }

    /// Light the solid active highlight on the 0-based match `index` of the
    /// stored ranges (the range stays in the wash too — the active paint's
    /// higher priority wins, doubly guaranteed by later registration
    /// order), scroll the match into the web view's own viewport when the
    /// document itself scrolls (the single full-page view — conversation
    /// blocks are self-sizing, the conversation's scroller reveals those),
    /// and return the match's vertical center as a fraction of the document
    /// height for that scroller. -1 = ranges missing (the document changed)
    /// or API unavailable — the model resets honestly.
    nonisolated static func activateScript(match index: Int) -> String {
        """
        (function () {
          if (typeof Highlight === 'undefined' || !window.CSS || !CSS.highlights) { return -1; }
          var ranges = window.__vireoFind;
          var i = \(index);
          if (!ranges || i < 0 || i >= ranges.length) { return -1; }
          var active = new Highlight(ranges[i]);
          active.priority = 1;
          CSS.highlights.set('\(activeHighlightName)', active);
          var r = document.createRange();
          r.setStart(ranges[i].startContainer, ranges[i].startOffset);
          r.setEnd(ranges[i].endContainer, ranges[i].endOffset);
          var rect = r.getBoundingClientRect();
          var docH = document.documentElement.scrollHeight;
          var absCenter = rect.top + rect.height / 2 + window.scrollY;
          if (docH > window.innerHeight + 1) {
            window.scrollTo(0, Math.max(0, absCenter - window.innerHeight / 2));
          }
          return docH > 0 ? Math.min(1, Math.max(0, absCenter / docH)) : 0;
        })()
        """
    }

    /// Drop only the ACTIVE paint — the block the stepper leaves keeps its
    /// amber washes (visible thread-wide matches is the point).
    nonisolated static var deactivateScript: String {
        """
        (function () {
          if (window.CSS && CSS.highlights) { CSS.highlights.delete('\(activeHighlightName)'); }
          return 0;
        })()
        """
    }

    /// Drop every find paint + the stored ranges (dismissal / query cleared).
    nonisolated static var clearScript: String {
        """
        (function () {
          if (window.CSS && CSS.highlights) {
            CSS.highlights.delete('\(highlightName)');
            CSS.highlights.delete('\(activeHighlightName)');
          }
          window.__vireoFind = null;
          return 0;
        })()
        """
    }

    /// Case-insensitive, non-overlapping occurrence count over one block's
    /// visible text — the FALLBACK engine's counter (WebKit < 17.2), beside
    /// WKWebView.find's own stepping. An innerText approximation of the
    /// matcher, same drift class as the scan script's (documented there).
    nonisolated static func countScript(for query: String) -> String {
        """
        (function () {
          var q = \(jsStringLiteral(query)).toLowerCase();
          if (!q) { return 0; }
          var t = ((document.body && document.body.innerText) || '').toLowerCase();
          var n = 0, i = t.indexOf(q);
          while (i !== -1) { n += 1; i = t.indexOf(q, i + q.length); }
          return n;
        })()
        """
    }

    /// Fallback engine only: where the current match (the document
    /// selection) sits in its block — the selection's center as a fraction
    /// of the document height (0 top … 1 bottom). Missing selection/height
    /// reports 0 (block top) — a safe reveal, never a throw.
    nonisolated static var selectionFractionScript: String {
        """
        (function () {
          var s = window.getSelection();
          if (!s || s.rangeCount === 0) { return 0; }
          var r = s.getRangeAt(0).getBoundingClientRect();
          var h = document.documentElement.scrollHeight;
          if (!h) { return 0; }
          return Math.min(1, Math.max(0, (r.top + r.height / 2 + window.scrollY) / h));
        })()
        """
    }
}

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

/// ⌘F find-in-message: the find bar's state machine + the WKWebView find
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
/// the one-target case, so its behavior is unchanged. The conversation
/// renders every block eagerly (a plain VStack, never lazy), so today the
/// counter covers the full thread; if the conversation ever renders lazily,
/// unrendered blocks won't register and the counter will honestly cover
/// only what's rendered (never a lying count).
///
/// Matching/stepping is `WKWebView.find(_:configuration:)` per block; the
/// totals are a host-initiated JS scan of each block's document text
/// (allowed even with content JS disabled — same channel as the height
/// measurer), so they're an approximation of WebKit's matcher, close enough
/// for a counter.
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

    /// The live query. Every edit recounts and jumps to the first match
    /// (find-as-you-type); clearing it clears the counts and the highlight.
    @Published var query = "" {
        didSet { if query != oldValue { search() } }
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
    /// the full-page web view scrolls itself via WKWebView.find.
    var revealBlock: ((Int, CGFloat) -> Void)?

    /// Per-block match counts from the last search, in block order.
    private var blockCounts: [Int] = []
    /// The selected match, tracked model-side so stepping knows when to
    /// cross into the next/previous block (WebKit only knows one document).
    private var position: ReaderFindPosition?

    private var searchTask: Task<Void, Never>?

    // MARK: - Intents

    func activate() {
        if !isVisible { isVisible = true }
        focusToken += 1
    }

    /// Esc / ✕ / any display change (new thread, mode flip, focus collapse,
    /// compose covering the reader): hide the bar, drop the query, and clear
    /// the match highlight. Equality-guarded — a dismiss while already closed
    /// publishes nothing.
    func dismiss() {
        guard isVisible else { return }
        isVisible = false
        query = ""   // didSet → search() clears the counts + the highlights
    }

    func findNext() { step(forward: true) }
    func findPrevious() { step(forward: false) }

    // MARK: - Engine

    /// Recount every block and select the thread's first match for the
    /// current query (runs on every query edit). Serialized through
    /// `searchTask` so a stale count can never land over a newer query's.
    private func search() {
        searchTask?.cancel()
        let q = query
        guard !q.isEmpty else {
            totalMatches = nil
            currentMatch = 0
            blockCounts = []
            position = nil
            clearHighlights()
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
            var counts: [Int] = []
            for view in targets {
                counts.append(await Self.countMatches(of: q, in: view))
                if Task.isCancelled { return }
            }
            guard let self, !Task.isCancelled, self.query == q else { return }
            self.blockCounts = counts
            self.totalMatches = counts.reduce(0, +)
            guard let first = Self.firstPosition(counts: counts, forward: true) else {
                self.position = nil
                self.currentMatch = 0
                self.clearHighlights()
                return
            }
            // Fresh query: drop every block's stale highlight, then select
            // match #1 from the top of its block.
            for view in targets { await Self.clearSelection(in: view) }
            let found = await Self.findStep(q, in: targets[first.block], forward: true)
            guard !Task.isCancelled, self.query == q else { return }
            guard found else { self.honestReset(); return }
            self.position = first
            self.currentMatch = Self.globalIndex(of: first, counts: counts)
            await self.reveal(first, in: targets)
        }
    }

    /// Advance the selection to the next/previous match, crossing block
    /// boundaries sequentially and wrapping at the thread's ends.
    private func step(forward: Bool) {
        let q = query
        guard !q.isEmpty, let total = totalMatches, total > 0 else { return }
        let targets = Self.orderedTargets
        // Registration churned under an open bar (e.g. a sync spliced a new
        // reply into the thread) — recount rather than stepping stale indices.
        guard targets.count == blockCounts.count else { search(); return }
        guard let next = Self.stepped(from: position, counts: blockCounts, forward: forward) else { return }
        let counts = blockCounts
        let current = position
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            // Crossing blocks: clear the highlight the stepper leaves behind,
            // then reset the destination's selection so the find anchors at
            // its edge — no selection + wraps means a forward find lands on
            // the block's FIRST match and a backward find on its LAST, which
            // is exactly the entry semantics sequential stepping needs.
            // Within one block, WKWebView.find continues from the current
            // selection (and wraps within the block when it's the only one
            // with matches — the single-message behavior, unchanged).
            if current?.block != next.block {
                if let cur = current, targets.indices.contains(cur.block) {
                    await Self.clearSelection(in: targets[cur.block])
                }
                await Self.clearSelection(in: targets[next.block])
            }
            let found = await Self.findStep(q, in: targets[next.block], forward: forward)
            guard let self, !Task.isCancelled, self.query == q else { return }
            guard found else {
                // The document changed under us (the counts are an innerText
                // approximation of WebKit's matcher) — honest empty state.
                self.honestReset()
                return
            }
            self.position = next
            self.currentMatch = Self.globalIndex(of: next, counts: counts)
            await self.reveal(next, in: targets)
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

    /// WKWebView.find leaves the match as the document selection — clearing
    /// the selection in every registered block clears every highlight
    /// (including blocks the stepper left earlier).
    private func clearHighlights() {
        for view in Self.orderedTargets {
            view.evaluateJavaScript("window.getSelection().removeAllRanges()", completionHandler: nil)
        }
    }

    /// Ask the conversation to scroll the active match on-screen (no-op when
    /// `revealBlock` is unset — the single-message view scrolls itself). The
    /// match's vertical fraction within its block rides along so the scroller
    /// can bring the match itself, not just the block's top, into view.
    private func reveal(_ p: ReaderFindPosition, in targets: [WKWebView]) async {
        guard revealBlock != nil, targets.indices.contains(p.block) else { return }
        let fraction = await Self.selectionFraction(in: targets[p.block])
        revealBlock?(p.block, min(max(fraction, 0), 1))
    }

    // MARK: - WebKit calls (completion-handler forms on purpose)
    //
    // The async `evaluateJavaScript(_:)` overload traps when the script
    // evaluates to null/undefined (nil result + nil error crashes the bridge),
    // so these wrap the completion-handler forms explicitly.

    private static func countMatches(of query: String, in webView: WKWebView) async -> Int {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(countScript(for: query)) { result, _ in
                continuation.resume(returning: (result as? NSNumber)?.intValue ?? 0)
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
    /// breaking (or injecting into) the count script.
    nonisolated static func jsStringLiteral(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [s]),
              let json = String(data: data, encoding: .utf8), json.count >= 2 else {
            return "\"\""
        }
        return String(json.dropFirst().dropLast())
    }

    /// Case-insensitive, non-overlapping occurrence count over one block's
    /// visible text — the counter beside WKWebView.find's own stepping.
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

    /// Where the current match sits in its block: the selection's center as a
    /// fraction of the document height (0 top … 1 bottom). Conversation
    /// blocks are self-sizing (they never scroll internally), so the client
    /// rect plus scrollY IS the document position; missing selection/height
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

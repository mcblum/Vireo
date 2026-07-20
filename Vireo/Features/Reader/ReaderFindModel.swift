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
/// ruling 2026-07-19): every rendered message block's web view registers as
/// a target (ordered top → bottom); the count aggregates across blocks
/// ("7 of 23" spans the thread) and stepping runs sequentially — past the
/// last match of block N onto the first match of block N+1, wrapping at the
/// thread's ends. A single-message render is just the one-target case. The
/// conversation renders every block eagerly (a plain VStack, never lazy);
/// if it ever renders lazily, unrendered blocks won't register and the
/// counter will honestly cover only what's rendered.
///
/// ONE engine, highlight-or-nothing (owner escalation 2026-07-20, round 3:
/// the WKWebView.find selection fallback caused every grey artifact and was
/// DELETED — nothing in this file ever calls `WKWebView.find` or touches
/// the document selection, so a grey mark is structurally impossible). One
/// host-initiated JS scan per block (the sanctioned channel — page JS stays
/// disabled; the CSS Custom Highlight API mutates NO DOM) walks the text,
/// stores a StaticRange per match, ALWAYS returns the count, and paints the
/// `vireo-find` amber wash when the API exists (WebKit 17.2 / macOS 14.2 —
/// matches the 14.x deployment floor except 14.0/14.1, where the bar still
/// counts, steps, and scrolls, just without paint; logged once). Stepping
/// moves the solid `vireo-find-active` highlight. Styling:
/// `MailWebView.findHighlightCSS`; colors: `Theme.findCSSVariables`.
///
/// Ordering: async JS cannot be recalled once dispatched, so every script
/// carries a monotonic GENERATION token and each document no-ops anything
/// older than the newest it has executed (see `generation`) — stale
/// keystroke scans and activates drop instead of repainting (owner repro
/// 2026-07-20 16:08).
///
/// Ground truth for the painting behavior is `ReaderFindWebKitTests` — REAL
/// WKWebViews loading the REAL wrapped documents, asserting the ACTUALLY
/// painted state (three rounds of string-pin-only verification shipped
/// broken paints; never again), including forced out-of-order execution.
/// Every JS round-trip in this file logs through `DebugLog` (op, block,
/// generation, result/error) so a field report is diagnosable from
/// ~/Library/Logs/Vireo/vireo.log.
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
        // POSITION-EXCLUSIVE: one position, one view — the LATEST claimant
        // wins and any other instance holding the slot is evicted. Duplicate
        // instances per position are how scans went to a hidden twin while
        // the displayed view kept stale paints (owner repro 2026-07-20
        // 16:24); registration is also window-gated at the caller
        // (PMWebView.findRegistrationIndex), so an off-screen instance
        // cannot claim a slot at all.
        let evicted = registrations.filter { $0.index == index && $0.id != id && $0.view != nil }
        for r in evicted {
            DebugLog.log("find: register b\(index) EVICTS v=\(identity(r.view))")
        }
        registrations.removeAll { $0.view == nil || ($0.index == index && $0.id != id) }
        if let existing = registrations.firstIndex(where: { $0.id == id }) {
            registrations[existing].index = index
        } else {
            registrations.append(Registration(id: id, index: index, view: view))
            DebugLog.log("find: register b\(index) v=\(identity(view)) win=\(view.window != nil ? 1 : 0)")
        }
    }

    static func unregister(_ view: WKWebView) {
        let id = ObjectIdentifier(view)
        if registrations.contains(where: { $0.id == id }) {
            DebugLog.log("find: unregister v=\(identity(view))")
        }
        registrations.removeAll { $0.id == id || $0.view == nil }
    }

    /// Short, stable instance tag for the find log lines — lets a field
    /// report show WHICH web view instance a scan/registration hit (the
    /// 16:24 repro was only explicable once instance identity was visible).
    private static func identity(_ view: WKWebView?) -> String {
        guard let view else { return "gone" }
        return String(UInt(bitPattern: ObjectIdentifier(view).hashValue) & 0xFFFF, radix: 16)
    }

    /// TESTING seam (ReaderFindTests / ReaderFindWebKitTests): the unit-test
    /// host runs the REAL app, whose reader may have registered live web
    /// views here — a deterministic test parks them, registers its own
    /// views, and restores the parked set on teardown by re-`register`ing.
    static func parkRegistrationsForTesting() -> [(view: WKWebView, index: Int)] {
        let parked = registrations.compactMap { r in r.view.map { (view: $0, index: r.index) } }
        registrations = []
        return parked
    }

    /// Every live registration in visual order (top block first) — used by
    /// the CLEAR paths, which should reach even an instance that slipped
    /// off-screen still painted.
    private static var orderedTargets: [WKWebView] {
        registrations
            .compactMap { r in r.view.map { (index: r.index, view: $0) } }
            .sorted { $0.index < $1.index }
            .map(\.view)
    }

    /// The ON-SCREEN targets, for searching: a window-less instance is never
    /// scanned or counted (belt — registration itself is window-gated now),
    /// and each skip is logged so a field report shows the divergence.
    private static var onScreenTargets: [WKWebView] {
        registrations
            .compactMap { r in r.view.map { (index: r.index, view: $0) } }
            .sorted { $0.index < $1.index }
            .compactMap { entry in
                guard entry.view.window != nil else {
                    DebugLog.log("find: scan b\(entry.index) SKIPPED offscreen-instance v=\(identity(entry.view))", level: .warn)
                    return nil
                }
                return entry.view
            }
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
    /// and repaint every wash with the bar already closed. A closed bar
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

    /// Monotonic operation generation (owner repro 2026-07-20 16:08, log-
    /// verified): every keystroke fires one async scan per block, and Swift-
    /// side task cancellation cannot recall JS that is already dispatched —
    /// a slow block's "ve" scan landed AFTER the final "very" scan and
    /// repainted stale prefix washes; a stale activate left the previous
    /// query's SOLID paint sitting in another block. Every scan/activate/
    /// deactivate/clear script now carries this token; each document stores
    /// the highest generation it has executed and NO-OPS anything older
    /// (replying a stale marker, logged as "STALE dropped"). `search` bumps
    /// it per query; `clearAllFindState` bumps it too, so a late scan can
    /// never repaint after Esc/Done/empty.
    private var generation = 0

    /// Per-block match counts from the last search, in block order.
    private var blockCounts: [Int] = []
    /// The selected match, tracked model-side so stepping knows when to
    /// cross into the next/previous block (a web view only knows its own
    /// document).
    private var position: ReaderFindPosition?

    /// Log the paint-unavailable condition (WebKit < 17.2 — the bar still
    /// counts/steps/scrolls, just without paint) once per process.
    private static var loggedNoPaint = false
    private static func noteHighlightUnavailable() {
        guard !loggedNoPaint else { return }
        loggedNoPaint = true
        DebugLog.log("find: CSS Custom Highlight API unavailable (WebKit < 17.2) — matches count and step but do not paint", level: .warn)
    }

    private var searchTask: Task<Void, Never>?

    // MARK: - Intents

    func activate() {
        if !isVisible { isVisible = true }
        focusToken += 1
    }

    /// THE one close routine — every path that hides the bar funnels here:
    /// Esc (ReaderView's AppKit key monitor + the field's `.onExitCommand`
    /// belt), the bar's ✕ Done button, and the reader's display-change hooks
    /// all invoke exactly this. Hides the bar, then wipes the match state
    /// and every paint in every registered target via `clearAllFindState` —
    /// directly, NOT via the query didSet (which is deliberately inert once
    /// the bar is closed; see `query`). Equality-guarded — a dismiss while
    /// already closed publishes nothing.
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
    /// the query empty, reset the match state, and issue the clear script
    /// to EVERY registered block target.
    private func clearAllFindState() {
        searchTask?.cancel()
        generation += 1   // outrank every in-flight scan/activate — a late one
                          // must never repaint after Esc/Done/empty (16:08 repro)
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
    /// current query (runs on every query edit). One scan per block walks
    /// the text, stores the ranges, paints the wash (when the API exists),
    /// and returns the count. Serialized through `searchTask` so a stale
    /// scan can never land over a newer query's.
    private func search() {
        searchTask?.cancel()
        let q = query
        guard !q.isEmpty else {
            // The user emptied the field with the bar still open — same full
            // clear as a dismissal (the ONE routine; see clearAllFindState).
            clearAllFindState()
            return
        }
        let targets = Self.onScreenTargets
        generation += 1
        let gen = generation
        DebugLog.log("find: search len=\(q.count) targets=\(targets.count) gen=\(gen)")
        guard !targets.isEmpty else {
            totalMatches = 0   // no rendered document (DEV_NO_WEBKIT) — honest zero
            currentMatch = 0
            blockCounts = []
            position = nil
            return
        }
        searchTask = Task { [weak self] in
            var counts: [Int] = []
            var paintedEverywhere = true
            for (i, view) in targets.enumerated() {
                let raw = await Self.evaluate(Self.scanScript(for: q, generation: gen),
                                              op: "scan g\(gen) v=\(Self.identity(view)) win=\(view.window != nil ? 1 : 0)",
                                              block: i, in: view)
                if Self.isStaleReply(raw) {
                    // A newer generation already executed in this document —
                    // this whole search is superseded; its state would be
                    // discarded by the query guard below anyway.
                    DebugLog.log("find: scan b\(i) gen=\(gen) STALE dropped")
                    return
                }
                // nil (evaluation error, already logged) reads as an honest
                // zero — an unreadable block simply contributes no matches.
                let scanned = Self.parseScanResult(raw) ?? (count: 0, painted: true)
                counts.append(scanned.count)
                paintedEverywhere = paintedEverywhere && scanned.painted
                if Task.isCancelled { return }
            }
            if !paintedEverywhere { Self.noteHighlightUnavailable() }
            guard let self, !Task.isCancelled, self.query == q, self.generation == gen else { return }
            self.blockCounts = counts
            self.totalMatches = counts.reduce(0, +)
            guard let first = Self.firstPosition(counts: counts, forward: true) else {
                self.position = nil
                self.currentMatch = 0
                self.clearHighlights()
                return
            }
            // The scan painted every wash; light up match #1.
            let fraction = await Self.activate(match: first.match - 1, block: first.block,
                                               generation: gen, in: targets[first.block])
            guard !Task.isCancelled, self.query == q, self.generation == gen else { return }
            guard fraction != Self.staleFraction else { return }   // superseded — a newer op owns the paints
            guard fraction >= 0 else { self.honestReset(); return }
            self.position = first
            self.currentMatch = Self.globalIndex(of: first, counts: counts)
            self.reveal(block: first.block, fraction: fraction)
        }
    }

    /// Advance the active match to the next/previous one, crossing block
    /// boundaries sequentially and wrapping at the thread's ends. Every
    /// block KEEPS its amber washes (visible thread-wide matches is the
    /// point) — only the solid active paint moves.
    private func step(forward: Bool) {
        let q = query
        guard !q.isEmpty, let total = totalMatches, total > 0 else { return }
        let targets = Self.onScreenTargets   // the same set the search counted
        // Registration churned under an open bar (e.g. a sync spliced a new
        // reply into the thread) — rescan rather than stepping stale indices.
        guard targets.count == blockCounts.count else {
            DebugLog.log("find: step targets=\(targets.count) counts=\(blockCounts.count) — registry churned, rescanning")
            search()
            return
        }
        guard let next = Self.stepped(from: position, counts: blockCounts, forward: forward) else { return }
        let counts = blockCounts
        let current = position
        let gen = generation   // steps belong to their search's generation
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            // Crossing blocks: drop the active paint from the block the
            // stepper leaves (its washes stay), then light the destination.
            if let cur = current, cur.block != next.block,
               targets.indices.contains(cur.block) {
                _ = await Self.evaluate(Self.deactivateScript(generation: gen),
                                        op: "deactivate g\(gen)", block: cur.block,
                                        in: targets[cur.block])
            }
            let fraction = await Self.activate(match: next.match - 1, block: next.block,
                                               generation: gen, in: targets[next.block])
            guard let self, !Task.isCancelled, self.query == q, self.generation == gen else { return }
            guard fraction != Self.staleFraction else { return }   // superseded — a newer op owns the paints
            guard fraction >= 0 else {
                // The stored ranges are gone — the document changed under us
                // (a display change normally dismisses the bar first).
                // Honest empty state, never a made-up index.
                self.honestReset()
                return
            }
            self.position = next
            self.currentMatch = Self.globalIndex(of: next, counts: counts)
            self.reveal(block: next.block, fraction: fraction)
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

    /// Drop every find paint + the stored ranges in every registered block.
    /// Carries the CURRENT generation (bumped by clearAllFindState before it
    /// calls here), so the clear outranks — and gen-gates out — every
    /// in-flight scan/activate.
    private func clearHighlights() {
        let gen = generation
        for (i, view) in Self.orderedTargets.enumerated() {
            view.evaluateJavaScript(Self.clearScript(generation: gen)) { _, error in
                if let error { DebugLog.log("find: clear g\(gen) b\(i) ERROR \(error.localizedDescription)", level: .warn) }
            }
        }
    }

    /// Hand the active match's position to the conversation's scroller
    /// (no-op when `revealBlock` is unset — the single full-page view
    /// scrolls itself inside the activate script instead).
    private func reveal(block: Int, fraction: CGFloat) {
        revealBlock?(block, min(max(fraction, 0), 1))
    }

    // MARK: - WebKit calls (completion-handler forms on purpose)
    //
    // The async `evaluateJavaScript(_:)` overload traps when the script
    // evaluates to null/undefined (nil result + nil error crashes the bridge),
    // so these wrap the completion-handler form explicitly. EVERY call routes
    // through `evaluate`, which logs op/block/result-or-error to DebugLog —
    // the diagnosability the first three field reports lacked.

    private static func evaluate(_ script: String, op: String, block: Int,
                                 in webView: WKWebView) async -> Any? {
        await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script) { result, error in
                if let error {
                    DebugLog.log("find: \(op) b\(block) ERROR \(error.localizedDescription)", level: .warn)
                } else {
                    DebugLog.log("find: \(op) b\(block) → \(Self.loggable(result))")
                }
                continuation.resume(returning: result)
            }
        }
    }

    /// Compact result description for the find log lines.
    private static func loggable(_ result: Any?) -> String {
        switch result {
        case let dict as [String: Any]:
            return dict.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
        case let n as NSNumber:
            return n.stringValue
        case .none:
            return "nil"
        case .some(let other):
            return String(describing: type(of: other))
        }
    }

    /// Light the solid active highlight on the 0-based match `index` of this
    /// block's stored ranges and report the match's vertical fraction;
    /// -1 = the ranges are gone (document changed); `staleFraction` (-2) =
    /// a newer generation owns this document — the caller abandons quietly.
    private static func activate(match index: Int, block: Int, generation: Int,
                                 in webView: WKWebView) async -> CGFloat {
        let raw = await evaluate(activateScript(match: index, generation: generation),
                                 op: "activate(\(index)) g\(generation)", block: block, in: webView)
        let fraction = CGFloat((raw as? NSNumber)?.doubleValue ?? -1)
        if fraction == staleFraction {
            DebugLog.log("find: activate b\(block) gen=\(generation) STALE dropped")
        }
        return fraction
    }

    // MARK: - Pure logic (test pins — ReaderFindTests)

    /// The registered highlight names — `MailWebView.findHighlightCSS`
    /// styles exactly these (the pairing is pinned in ReaderFindTests).
    nonisolated static let highlightName = "vireo-find"
    nonisolated static let activeHighlightName = "vireo-find-active"

    /// The activate script's "a newer generation owns this document" reply.
    nonisolated static let staleFraction: CGFloat = -2

    /// Whether a script reply is the generation-guard's stale marker — the
    /// dispatching operation was superseded and must drop its results.
    nonisolated static func isStaleReply(_ raw: Any?) -> Bool {
        guard let dict = raw as? [String: Any] else { return false }
        return (dict["stale"] as? Bool ?? (dict["stale"] as? NSNumber)?.boolValue) == true
    }

    /// The scan script's `{count, painted}` reply → Swift. nil = the reply
    /// isn't a scan result (evaluation error, or the stale marker — check
    /// `isStaleReply` first): the caller treats the block as an honest zero.
    nonisolated static func parseScanResult(_ raw: Any?) -> (count: Int, painted: Bool)? {
        guard let dict = raw as? [String: Any],
              dict["stale"] == nil,
              let count = (dict["count"] as? NSNumber)?.intValue,
              let painted = dict["painted"] as? Bool ?? (dict["painted"] as? NSNumber)?.boolValue
        else { return nil }
        return (count: max(0, count), painted: painted)
    }

    /// The generation guard every find script starts with: each document
    /// remembers the highest generation it has executed; anything older
    /// no-ops without touching paints or stored state. Swift-side task
    /// cancellation cannot recall already-dispatched JS (the 16:08 repro:
    /// a slow "ve" scan landed after the final "very" scan and repainted
    /// stale washes) — this closes that class IN the document, where the
    /// ordering actually happens.
    nonisolated static func generationGuardJS(_ generation: Int, staleReturn: String) -> String {
        """
        var gen = \(generation);
          if (window.__vireoFindGen === undefined) { window.__vireoFindGen = 0; }
          if (gen < window.__vireoFindGen) { return \(staleReturn); }
          window.__vireoFindGen = gen;
        """
    }

    /// Persistent-highlight accessors: ONE `Highlight` object per name per
    /// document, created and registered once, MUTATED forever after
    /// (`clear()` / `add()`) — `CSS.highlights.delete()` is never called by
    /// any find script. Owner repro 2026-07-20 17:33 (macOS 26 Tahoe /
    /// WebKit 26): the registry and every scan were proven correct, yet
    /// deleted highlights left their PIXELS on screen — WebKit fails to
    /// invalidate the previously-highlighted regions on registry removal,
    /// while mutations of a live registered Highlight invalidate correctly
    /// (new paints always rendered right, in every round). Workaround rung
    /// 1 of the agreed ladder (mutate → collapsed-range nudge → forced
    /// style invalidation); escalate only on pixel evidence.
    nonisolated static var persistentHighlightsJS: String {
        """
        var washH = function () {
            var h = window.__vireoFindWashH;
            if (!h) { h = new Highlight(); window.__vireoFindWashH = h; }
            if (CSS.highlights.get('\(highlightName)') !== h) { CSS.highlights.set('\(highlightName)', h); }
            return h;
          };
          var activeH = function () {
            var h = window.__vireoFindActiveH;
            if (!h) { h = new Highlight(); h.priority = 1; window.__vireoFindActiveH = h; }
            if (CSS.highlights.get('\(activeHighlightName)') !== h) { CSS.highlights.set('\(activeHighlightName)', h); }
            return h;
          };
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

    /// ONE scan does everything: walk the block's rendered text nodes
    /// (TreeWalker; style/script/title and `checkVisibility`-hidden subtrees
    /// excluded), find every case-insensitive match of the query — including
    /// matches spanning text-node boundaries (formatting spans split "hello"
    /// into "he"/"llo") — store their StaticRanges on the page, paint the
    /// amber wash over ALL of them when the Highlight API exists, and reply
    /// `{count, painted}`. The count NEVER depends on the API (StaticRange
    /// is macOS 11+): on WebKit < 17.2 the bar counts and steps unpainted
    /// (`painted: false`, logged once by the model). A mid-load document
    /// (no body yet) or a thrown walk replies an honest zero.
    ///
    /// Match semantics — shared by the count and the paints BY CONSTRUCTION
    /// (the same ranges drive both). Documented approximations: runs of
    /// whitespace match literally (not collapsed as rendered); adjacent
    /// blocks' text concatenates without a separator, so a query can in
    /// principle straddle a block boundary; locale-sensitive lowercasing
    /// that changes string length (e.g. İ) can skew offsets — tolerated.
    nonisolated static func scanScript(for query: String, generation: Int) -> String {
        """
        (function () {
          \(generationGuardJS(generation, staleReturn: "{ stale: true, gen: gen }"))
          var api = (typeof Highlight !== 'undefined' && window.CSS && CSS.highlights) ? true : false;
          var q = \(jsStringLiteral(query)).toLowerCase();
          \(persistentHighlightsJS)
          if (api) {
            washH().clear();
            activeH().clear();
          }
          window.__vireoFind = null;
          if (!q || !document.body) { return { count: 0, painted: api, reason: 'no-body' }; }
          try {
            var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
              acceptNode: function (node) {
                var p = node.parentElement;
                if (!p) { return NodeFilter.FILTER_REJECT; }
                var t = p.tagName;
                if (t === 'STYLE' || t === 'SCRIPT' || t === 'NOSCRIPT' || t === 'TITLE' || t === 'TEMPLATE') {
                  return NodeFilter.FILTER_REJECT;
                }
                return NodeFilter.FILTER_ACCEPT;
              }
            });
            var nodes = [], starts = [], text = '';
            var n;
            while ((n = walker.nextNode())) { nodes.push(n); starts.push(text.length); text += n.data; }
            var hay = text.toLowerCase();
            var place = function (off) {
              var lo = 0, hi = nodes.length - 1;
              while (lo < hi) { var mid = (lo + hi + 1) >> 1; if (starts[mid] <= off) { lo = mid; } else { hi = mid - 1; } }
              return { node: nodes[lo], offset: off - starts[lo] };
            };
            var ranges = [];
            var i = hay.indexOf(q);
            while (i !== -1) {
              var s = place(i), e = place(i + q.length - 1);
              ranges.push(new StaticRange({ startContainer: s.node, startOffset: s.offset,
                                            endContainer: e.node, endOffset: e.offset + 1 }));
              i = hay.indexOf(q, i + q.length);
            }
            window.__vireoFind = ranges;
            if (api && ranges.length) {
              var wash = washH();
              for (var k = 0; k < ranges.length; k++) { wash.add(ranges[k]); }
            }
            return { count: ranges.length, painted: api, nodes: nodes.length };
          } catch (err) {
            // The error TEXT rides back so a field report's vireo.log names
            // the actual JS failure (round-3 lesson: silent zeros hid it).
            return { count: 0, painted: api, reason: 'threw: ' + err };
          }
        })()
        """
    }

    /// Light the solid active highlight on the 0-based match `index` of the
    /// stored ranges (paint only when the API exists — the range stays in
    /// the wash too; the active paint's higher priority wins), scroll the
    /// match into the web view's own viewport when the document itself
    /// scrolls (the single full-page view — conversation blocks are
    /// self-sizing, the conversation's scroller reveals those), and return
    /// the match's vertical center as a fraction of the document height for
    /// that scroller. -1 = ranges missing (the document changed) — the
    /// model resets honestly.
    nonisolated static func activateScript(match index: Int, generation: Int) -> String {
        """
        (function () {
          \(generationGuardJS(generation, staleReturn: "-2"))
          var ranges = window.__vireoFind;
          var i = \(index);
          if (!ranges || i < 0 || i >= ranges.length) { return -1; }
          if (typeof Highlight !== 'undefined' && window.CSS && CSS.highlights) {
            \(persistentHighlightsJS)
            var active = activeH();
            active.clear();
            active.add(ranges[i]);
          }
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
    /// amber washes (visible thread-wide matches is the point). Gen-gated:
    /// a stale deactivate must not erase a newer operation's active paint.
    /// Mutates the persistent object (never `CSS.highlights.delete` — the
    /// WebKit no-repaint path; see `persistentHighlightsJS`).
    nonisolated static func deactivateScript(generation: Int) -> String {
        """
        (function () {
          \(generationGuardJS(generation, staleReturn: "-2"))
          if (window.__vireoFindActiveH) { window.__vireoFindActiveH.clear(); }
          return 0;
        })()
        """
    }

    /// Drop every find paint + the stored ranges (dismissal / query cleared).
    /// Gen-gated like everything else — the caller bumps the generation
    /// first, so a live clear always executes AND outranks in-flight scans.
    /// Mutates the persistent objects (never `CSS.highlights.delete` — the
    /// WebKit no-repaint path; see `persistentHighlightsJS`).
    nonisolated static func clearScript(generation: Int) -> String {
        """
        (function () {
          \(generationGuardJS(generation, staleReturn: "-2"))
          if (window.__vireoFindWashH) { window.__vireoFindWashH.clear(); }
          if (window.__vireoFindActiveH) { window.__vireoFindActiveH.clear(); }
          window.__vireoFind = null;
          return 0;
        })()
        """
    }
}

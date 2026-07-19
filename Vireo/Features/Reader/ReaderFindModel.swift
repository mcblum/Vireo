import Foundation
import Combine
import WebKit

/// ⌘F find-in-message: the find bar's state machine + the WKWebView find
/// engine behind it. Its own ObservableObject (the SelectionModel pattern —
/// see "AppState stays spare"): the query churns per keystroke and the match
/// index per step, so only the bar (`ReaderFindBar`) observes this model and
/// re-renders — never ReaderView, never the window. AppState holds the
/// reference (`state.readerFind`) so the Edit ▸ Find menu commands and the
/// reader's dismissal hooks can reach it without observing.
///
/// Scope: find searches the reader's ACTIVE message — the same rendered
/// document ⌘P prints (the single full-page view, or the active block of a
/// conversation). Matching/stepping is `WKWebView.find(_:configuration:)`;
/// the total count is a host-initiated JS scan of the document text (allowed
/// even with content JS disabled — same channel as the height measurer), so
/// it's an approximation of WebKit's matcher, close enough for a counter.
@MainActor
final class ReaderFindModel: ObservableObject {
    /// The web view find acts on — the view rendering the reader's ACTIVE
    /// message, registered by `MailWebView` alongside `MessagePrinter.target`
    /// (same weak, active-render-wins semantics as ⌘P). In DEV_NO_WEBKIT
    /// dev-run builds no web view ever renders, so no target registers and
    /// the find bar no-ops ("No matches") — same guard as ⌘P and the other
    /// WebKit-only paths; NSTextFinder over the native fallback isn't worth
    /// the plumbing for a harness-only body.
    static weak var target: WKWebView?

    /// Whether the find bar is mounted in the reader.
    @Published private(set) var isVisible = false

    /// The live query. Every edit recounts and jumps to the first match
    /// (find-as-you-type); clearing it clears the counts and the highlight.
    @Published var query = "" {
        didSet { if query != oldValue { search() } }
    }

    /// Total matches in the active message. nil = nothing to count yet
    /// (empty query), so the bar shows no counter at all.
    @Published private(set) var totalMatches: Int?

    /// 1-based index of the current match (0 = none).
    @Published private(set) var currentMatch = 0

    /// Bumped on every activation so the bar (re)focuses its field — ⌘F with
    /// the bar already open refocuses rather than toggling.
    @Published private(set) var focusToken = 0

    private var searchTask: Task<Void, Never>?

    // MARK: - Intents

    func activate() {
        if !isVisible { isVisible = true }
        focusToken += 1
    }

    /// Esc / ✕ / any display change (new thread, mode flip, block retarget,
    /// compose covering the reader): hide the bar, drop the query, and clear
    /// the match highlight. Equality-guarded — a dismiss while already closed
    /// publishes nothing.
    func dismiss() {
        guard isVisible else { return }
        isVisible = false
        query = ""   // didSet → search() clears the counts + the highlight
    }

    func findNext() { step(forward: true) }
    func findPrevious() { step(forward: false) }

    // MARK: - Engine

    /// Recount and select the first match for the current query (runs on every
    /// query edit). Serialized through `searchTask` so a stale count can never
    /// land over a newer query's.
    private func search() {
        searchTask?.cancel()
        let q = query
        guard !q.isEmpty else {
            totalMatches = nil
            currentMatch = 0
            clearHighlight()
            return
        }
        guard let webView = Self.target else {
            totalMatches = 0   // no rendered document (DEV_NO_WEBKIT) — honest zero
            currentMatch = 0
            return
        }
        searchTask = Task { [weak self, weak webView] in
            guard let self, let webView else { return }
            let count = await Self.countMatches(of: q, in: webView)
            guard !Task.isCancelled, self.query == q else { return }
            self.totalMatches = count
            guard count > 0 else { self.currentMatch = 0; self.clearHighlight(); return }
            // Start from the top for a fresh query, then select match #1.
            await Self.clearSelection(in: webView)
            let found = await Self.findStep(q, in: webView, forward: true)
            guard !Task.isCancelled, self.query == q else { return }
            self.currentMatch = found ? 1 : 0
        }
    }

    /// Advance the selection to the next/previous match (wraps at the ends).
    private func step(forward: Bool) {
        let q = query
        guard !q.isEmpty, let total = totalMatches, total > 0,
              let webView = Self.target else { return }
        searchTask?.cancel()
        searchTask = Task { [weak self, weak webView] in
            guard let webView else { return }
            let found = await Self.findStep(q, in: webView, forward: forward)
            guard let self, !Task.isCancelled, self.query == q else { return }
            if found {
                self.currentMatch = Self.advanced(from: self.currentMatch, total: total, forward: forward)
            } else {
                // The document changed under us (shouldn't happen — display
                // changes dismiss the bar) — show the honest empty state.
                self.totalMatches = 0
                self.currentMatch = 0
            }
        }
    }

    /// WKWebView.find leaves the match as the document selection — clearing
    /// the selection clears the highlight.
    private func clearHighlight() {
        guard let webView = Self.target else { return }
        webView.evaluateJavaScript("window.getSelection().removeAllRanges()", completionHandler: nil)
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

    // MARK: - Pure logic (test pins — ReaderFindTests)

    /// The next 1-based match index after stepping, wrapping at both ends
    /// (mirrors WKFindConfiguration.wraps = true).
    nonisolated static func advanced(from current: Int, total: Int, forward: Bool) -> Int {
        guard total > 0 else { return 0 }
        guard current > 0 else { return forward ? 1 : total }
        if forward { return current >= total ? 1 : current + 1 }
        return current <= 1 ? total : current - 1
    }

    /// The bar's counter label: nil = no counter (nothing searched yet),
    /// "No matches", or "3 of 17".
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

    /// Case-insensitive, non-overlapping occurrence count over the document's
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
}

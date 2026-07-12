import Foundation

/// Memo for the search dropdown's live suggestion counts, keyed by the EXACT
/// count query. Typing reshuffles the suggestion set on every keystroke, and
/// each row's count is a whole-index `notmuch count` subprocess — without a
/// cache, a set that settled back to already-priced rows (backspacing, the
/// field menu, re-focusing the bar) re-spawned the identical counts every
/// time, and those interactive-lane processes contended with the reload the
/// user was actually waiting on.
///
/// Counts are decoration (stale is fine, blocking is not — the rows render
/// blank/last-known until a number lands), so a short TTL stands in for
/// index-change invalidation: no plumbing, and a triaged/new message is at
/// most `ttl` seconds of off-by-one in a tooltip-grade number.
struct SuggestionCountCache {
    private var entries: [String: (value: Int, at: Date)] = [:]
    private let ttl: TimeInterval
    private let cap: Int

    init(ttl: TimeInterval = 30, cap: Int = 512) {
        self.ttl = ttl
        self.cap = cap
    }

    /// The canonical key: every input that changes what `notmuch count` would
    /// return must be in here — the projected terms, the sidebar scope the
    /// host ANDs them under, and the snoozed-exclusion flag.
    static func key(terms: String, scope: String, includeSnoozed: Bool) -> String {
        "\(scope)|\(terms)|snoozed:\(includeSnoozed)"
    }

    /// The cached count, or nil when absent or older than the TTL.
    func value(for key: String, now: Date = Date()) -> Int? {
        guard let entry = entries[key], now.timeIntervalSince(entry.at) < ttl else { return nil }
        return entry.value
    }

    mutating func set(_ value: Int, for key: String, now: Date = Date()) {
        // At capacity, evict the oldest entry (O(n) scan — n is small by design).
        if entries[key] == nil, entries.count >= cap,
           let oldest = entries.min(by: { $0.value.at < $1.value.at })?.key {
            entries.removeValue(forKey: oldest)
        }
        entries[key] = (value, now)
    }

    /// Test/diagnostic visibility.
    var count: Int { entries.count }
}

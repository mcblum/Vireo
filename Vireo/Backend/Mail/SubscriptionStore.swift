import Foundation
import SwiftUI

/// Persisted record of mailing lists the user is on — harvested from
/// `List-Unsubscribe` headers as mail is opened. A single JSON dict in Application
/// Support, keyed by sender address so repeats collapse to one entry.
@MainActor
final class SubscriptionStore: ObservableObject {
    @Published private(set) var items: [String: Subscription] = [:] {
        // Recomputed only when `items` actually changes — AppState.newsletterSenders
        // is read repeatedly from inside view bodies (search-query getters), and
        // `all` sorts the whole set by lastSeen on every call; on a large store
        // (subscriptions.json runs ~264KB for a heavy inbox) that resort was
        // measurable list/search-bar render cost for a value that doesn't need
        // sorting at all. See AppState.newsletterSenders.
        didSet { cachedSenderEmailsLowercased = items.values.map { $0.senderEmail.lowercased() } }
    }
    /// Bumps on every mutation so a `NativeList` knows to reload (in-place changes to
    /// the dict aren't a scalar the table can diff).
    @Published private(set) var revision = 0
    private var storeURL: URL { BundledTools.supportDirectory.appendingPathComponent("subscriptions.json") }

    /// Cached, lowercased sender-email list — see the `items` didSet above.
    private(set) var cachedSenderEmailsLowercased: [String] = []

    init() { load() }

    /// All subscriptions, most-recently-seen first.
    var all: [Subscription] { items.values.sorted { $0.lastSeen > $1.lastSeen } }

    func record(_ sub: Subscription) {
        if var existing = items[sub.id] {
            // Never downgrade real List-Unsubscribe header info to a scavenged
            // body link — one HTML-only mail from the sender must not cost the
            // one-click POST every other mail advertises.
            if sub.info.fromBody != true || existing.info.fromBody == true {
                existing.info = sub.info
            }
            existing.senderName = sub.senderName
            existing.lastSubject = sub.lastSubject
            existing.lastSeen = sub.lastSeen
            items[sub.id] = existing
        } else {
            items[sub.id] = sub
        }
        revision += 1
        persist()
    }

    /// The user's manual override (row context menu): they finished — or undid —
    /// an unsubscribe in the browser, and Vireo has no way to know. Their word
    /// is recorded as their word, in both directions.
    func setUnsubscribed(_ key: String, _ value: Bool) {
        guard var s = items[key.lowercased()] else { return }
        s.unsubscribed = value
        items[key.lowercased()] = s
        revision += 1
        persist()
    }

    /// Keep the last N attempts per subscription — enough history to debug a
    /// flaky endpoint without the store growing forever.
    static let attemptCap = 10

    /// Append an unsubscribe attempt (the row's detail popover shows it raw) and
    /// optionally flip the unsubscribed flag. Since 0.0.49 the flag flips ONLY on
    /// EVIDENCE: knowable success (a one-click 2xx, a DoH fetch whose page reads
    /// as done) or a VERIFIED browser hand-off (the preflight probe saw the page
    /// answer 2xx — flipped optimistically and recorded as `.browserOptimistic`,
    /// owner's ruling 2026-07-19; `setUnsubscribed` is the correction path).
    /// Unverified hand-offs (browser, mailto) record the attempt and leave the
    /// row subscribed; a blind "opened the page" is not "unsubscribed" (field
    /// incident 2026-07-18: a failed browser hand-off displayed as success and
    /// got the entry forgotten).
    func recordAttempt(_ attempt: UnsubscribeAttempt, for key: String, markUnsubscribed: Bool) {
        guard var s = items[key.lowercased()] else { return }
        s.attempts = Array((s.attemptLog + [attempt]).suffix(Self.attemptCap))
        if markUnsubscribed { s.unsubscribed = true }
        items[key.lowercased()] = s
        revision += 1
        persist()
    }

    func remove(_ key: String) { items[key.lowercased()] = nil; revision += 1; persist() }

    // main-actor I/O: launch-only read of a small store, ordered behind pending writes.
    private func load() {
        guard let data = StoreWriter.shared.readSynchronously(storeURL) else { return }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let stored = try? dec.decode([String: Subscription].self, from: data) { items = stored }
    }

    private func persist() {
        StoreWriter.shared.write(items, to: storeURL, iso8601Dates: true)   // off main, in order (#21)
    }
}

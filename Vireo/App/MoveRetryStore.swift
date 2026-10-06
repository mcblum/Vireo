import Foundation

/// L3 state for FOLDER MOVES (`.moveTo`/`.moveBack`) — the durable analog of
/// the `spam-routing` marker tag. Trash/spam strandedness is detectable from
/// tags alone (tag says spam, file still in an INBOX folder), but a folder
/// move's DESTINATION lives nowhere in tags, so the failed intent itself is
/// parked here — on disk, because an outage that outlives the process must
/// not strand the move (field find 2026-09-04: a workflow filing failed
/// during a network flap and was never retried; the mail sat in the Inbox
/// while the workflow activity said it moved).
///
/// Lifecycle: `executeMailIntents` parks a batch on a retryable failure and
/// clears it on success; `retryStrandedMoves` (AppState's afterSync) re-offers
/// parked intents whose account's channel just synced OK — the channel's
/// success IS the reachability probe, so a still-down server never ties up
/// the serial op queue behind another long connect timeout.
///
/// Notification policy (owner ruling 2026-09-05): the "Move failed" banner
/// fires when a move is GIVEN UP — attempt cap reached or aged out — not on
/// every transient failure; a permanent refusal (the server answered NO)
/// banners immediately in the executor.
@MainActor
final class MoveRetryStore {

    struct Entry: Codable, Equatable {
        var intent: MailIntent
        var attempts: Int
        var firstFailed: Date
        var lastAttempt: Date
    }

    /// Give up after this many executor failures (the first failure parks
    /// with `attempts == 1`, so a move gets `maxAttempts - 1` retries).
    static let maxAttempts = 5
    /// Floor between attempts on one intent: a retry's own drain runs a sync,
    /// whose afterSync re-enters the reconcile — without the gap that would
    /// re-offer the just-failed intent immediately, burning the cap in one
    /// outage minute.
    static let minRetryGap: TimeInterval = 2 * 60
    /// A move still unlanded after this long is abandoned (with the banner)
    /// even with attempts left — the user should not learn about Tuesday's
    /// filing on Thursday.
    static let maxAge: TimeInterval = 24 * 60 * 60

    private(set) var entries: [Entry] = []

    private var storeURL: URL {
        BundledTools.supportDirectory.appendingPathComponent("move-retries.json")
    }

    init() { load() }

    /// Record a failed batch. Returns the intents this failure EXHAUSTED
    /// (attempt cap reached — removed from the store; the caller banners
    /// them). Kinds whose destination resolves at execution (trash/spam/
    /// rescue) never park — the tag-based reconciles self-heal those.
    func park(_ intents: [MailIntent], now: Date = Date()) -> [MailIntent] {
        var exhausted: [MailIntent] = []
        var changed = false
        for intent in intents where intent.owedFolder != nil {
            changed = true
            if let i = entries.firstIndex(where: { $0.intent == intent }) {
                entries[i].attempts += 1
                entries[i].lastAttempt = now
                if entries[i].attempts >= Self.maxAttempts {
                    exhausted.append(intent)
                    entries.remove(at: i)
                }
            } else {
                entries.append(Entry(intent: intent, attempts: 1,
                                     firstFailed: now, lastAttempt: now))
            }
        }
        if changed { persist() }
        return exhausted
    }

    /// A batch landed — forget anything parked for it (no-op for intents that
    /// were never parked, so the executor can call it unconditionally).
    func clear(_ intents: [MailIntent]) {
        let before = entries.count
        entries.removeAll { intents.contains($0.intent) }
        if entries.count != before { persist() }
    }

    /// The reconcile's pull: intents worth re-offering NOW (account synced OK,
    /// retry gap elapsed) plus the entries to ABANDON (aged out — removed
    /// here; the caller banners them). Offered entries stamp `lastAttempt` so
    /// the retry's own drain-sync pass can't re-offer them straight back.
    func dueForRetry(syncedOK: Set<String>, now: Date = Date())
        -> (retry: [MailIntent], gaveUp: [MailIntent]) {
        var retry: [MailIntent] = []
        var gaveUp: [MailIntent] = []
        var changed = false
        entries.removeAll { entry in
            guard now.timeIntervalSince(entry.firstFailed) >= Self.maxAge else { return false }
            gaveUp.append(entry.intent)
            changed = true
            return true
        }
        for i in entries.indices
        where syncedOK.contains(entries[i].intent.accountMaildir)
            && now.timeIntervalSince(entries[i].lastAttempt) >= Self.minRetryGap {
            entries[i].lastAttempt = now
            retry.append(entries[i].intent)
            changed = true
        }
        if changed { persist() }
        return (retry, gaveUp)
    }

    /// Transient vs. permanent, decided from the error's shape: a server that
    /// ANSWERED and refused (a tagged NO/BAD — `IMAPError.auth` wraps the
    /// status line) will refuse the retry too, so banner now; the config-shaped
    /// STARTTLS failure likewise. Everything else (connect timeouts, socket
    /// drops, DNS, transport TLS) is network-class and worth the post-sync
    /// retry. Unknown errors default to RETRYABLE: the attempt cap turns a
    /// mistaken park into a late banner, while a mistaken immediate banner
    /// cries wolf on every network blip.
    nonisolated static func isRetryable(_ error: Error) -> Bool {
        switch error {
        case IMAPClient.IMAPError.auth, IMAPClient.IMAPError.starttlsUnavailable:
            return false
        default:
            return true
        }
    }

    // MARK: - Persistence (the WorkflowStateStore pattern)

    private struct StoreFile: Codable {
        var entries: [Entry]
    }

    /// Rewrite every parked intent's folder paths after a label was renamed or
    /// re-parented. Without this a parked `.moveTo("Work/Clients")` retries
    /// against the old path, the server answers `NO [TRYCREATE]`, and the
    /// executor's create-and-retry idiom RE-CREATES the folder the user just
    /// renamed away.
    func rekey(accountMaildir: String, from old: String, to new: String) {
        var changed = false
        for i in entries.indices where entries[i].intent.accountMaildir == accountMaildir {
            guard let rekeyed = entries[i].intent.rekeyed(from: old, to: new) else { continue }
            entries[i].intent = rekeyed
            changed = true
        }
        if changed { persist() }
    }

    /// Lenient on purpose: entries decode one at a time, and an unreadable one
    /// is skipped instead of failing the whole file. `MailIntent.Kind` gains
    /// cases over time (0.0.74 added the label verbs), so a DOWNGRADE would
    /// otherwise hit one undecodable entry and silently drop every parked move
    /// with it — losing server work the user already believes is done.
    // main-actor I/O: launch-only read of a small store, ordered behind pending writes.
    private func load() {
        guard let data = StoreWriter.shared.readSynchronously(storeURL) else { return }
        if let decoded = try? JSONDecoder().decode(StoreFile.self, from: data) {
            entries = decoded.entries
            return
        }
        guard let raw = try? JSONDecoder().decode(LenientStoreFile.self, from: data) else { return }
        entries = raw.entries
        DebugLog.log("move-retries: skipped \(raw.skipped) unreadable entr(ies) — kept \(entries.count)")
    }

    /// Decodes the entries it understands and counts the ones it doesn't.
    ///
    /// Per-element leniency lives in `LenientEntry.init`, which never throws —
    /// so the array decodes in full and every element consumes itself. Doing it
    /// with `try?` around an unkeyed container's `decode` instead would be
    /// subtly wrong: a throwing `decode` is not guaranteed to advance
    /// `currentIndex`, which can spin the loop forever.
    private struct LenientStoreFile: Decodable {
        let entries: [Entry]
        let skipped: Int

        private enum CodingKeys: String, CodingKey { case entries }

        private struct LenientEntry: Decodable {
            let entry: Entry?
            init(from decoder: Decoder) throws { entry = try? Entry(from: decoder) }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let list = try container.decode([LenientEntry].self, forKey: .entries)
            entries = list.compactMap(\.entry)
            skipped = list.count - entries.count
        }
    }

    private func persist() {
        StoreWriter.shared.write(StoreFile(entries: entries), to: storeURL)   // off main, in order (#21)
    }
}

import Foundation

/// The discarded-drafts ledger — message-ids whose every copy must die, but
/// whose server copy may still exist because the IMAP delete is best-effort
/// network work. The 2026-08-07 field bug: a discard issued while the mail
/// server was unreachable swallowed the connection error, the server kept the
/// draft, and the next sync pulled it back down as a ghost thread item the
/// reader's Discard could never kill (each purge won the battle locally and
/// lost it to the following sync).
///
/// A tombstone is written the moment the user discards (or the draft is sent
/// — its Drafts-folder copies are equally obsolete) and holds until
/// `OutboxEngine.reconcileDiscardedDrafts()` gets one CLEAN pass: the server
/// heard the delete AND no local maildir copy remained at the start of the
/// pass. Entries age out as a backstop so a removed account can't pin one
/// forever. Persisted beside DraftStore's records so a discard survives
/// relaunch; the file is tiny (open discards only, normally empty).
struct DraftTombstones {

    struct Entry: Codable, Equatable {
        let messageID: String
        /// The owning account (`Account.id`), so the reconcile deletes from
        /// the right server. nil falls back to the default sending account.
        let accountAddress: String?
        let discardedAt: Date
    }

    /// Backstop only — the reconcile is the intended remover. Generous on
    /// purpose: a tombstone is a few bytes, a resurrected ghost is a bug.
    static let maxAge: TimeInterval = 30 * 24 * 3600

    private var url: URL {
        let d = BundledTools.supportDirectory.appendingPathComponent("Drafts", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("tombstones.json")
    }

    func add(messageID: String, accountAddress: String?, now: Date = Date()) {
        var entries = all(now: now)
        guard !entries.contains(where: { $0.messageID == messageID }) else { return }
        entries.append(Entry(messageID: messageID, accountAddress: accountAddress, discardedAt: now))
        write(entries)
    }

    func remove(messageID: String) {
        write(all().filter { $0.messageID != messageID })
    }

    func contains(_ messageID: String) -> Bool {
        all().contains { $0.messageID == messageID }
    }

    /// Every live tombstone, expired entries pruned (prune-on-read: the file
    /// self-heals without a maintenance pass).
    func all(now: Date = Date()) -> [Entry] {
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        let live = Self.pruned(entries, now: now)
        if live.count != entries.count { write(live) }
        return live
    }

    /// The age-out rule, pure so tests can pin it.
    static func pruned(_ entries: [Entry], now: Date) -> [Entry] {
        entries.filter { now.timeIntervalSince($0.discardedAt) < maxAge }
    }

    private func write(_ entries: [Entry]) {
        if entries.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        if let data = try? JSONEncoder().encode(entries) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

import Foundation

/// Inbox adoption — the missing half of inbox hygiene (SpamPipeline pass 1).
///
/// `notmuch new` applies `new.tags` (`unread;inbox`) only to message-ids it
/// has never indexed. When a NEW FILE arrives for an ALREADY-INDEXED message,
/// the file silently joins the existing message and no tags are applied. The
/// classic casualty: mail sent from one configured account to another — the
/// local Sent append indexes the message first, so when the recipient
/// account's INBOX copy syncs down it keeps only the sent-mail tags and never
/// surfaces in the inbox (field find 2026-07-23: 32 self-sent messages since
/// 2015, only 3 ever got `tag:inbox`). Same failure for any external move of
/// a known message INTO an inbox and for undoing a move out of one.
///
/// This pass adopts such arrivals: a message that gained a FRESH file
/// physically inside an account's INBOX folder gets `inbox` (+`unread` when
/// the copy carries no Seen flag). Candidate discovery is the same
/// lastmod-watermark sweep as `FallenEngine` (a new file rewrites the
/// message's file list, which bumps its lastmod like a tag write does), with
/// the same priming rule: no watermark / uuid changed → record and sweep
/// nothing, so a fresh clone (every file's birthtime = now) can't
/// mass-adopt twenty years of archived mail.
///
/// Three guards keep adoption from resurrecting mail the user filed away:
///
///  1. **The `vireo::unboxed` marker** — Vireo's own inbox-removing verbs
///     (the tag-only Gmail-style archive, and `moveToFolder`'s optimistic
///     inbox strip) stamp it, because both leave the file physically in the
///     INBOX maildir for a while (forever, for the tag-only archive). A
///     marked message is never adopted. The marker self-cleans once no
///     inbox-folder file remains (the move landed / the copy was expunged)
///     AND that has held for a grace period (`MarkerGrace`), so a LATER
///     genuine arrival adopts normally — but an INBOX copy still in flight
///     when the user moved the message (the 2026-10-04 Medium-digest race:
///     All Mail copy moved before its INBOX copy synced down) can't arrive to
///     an already-cleared marker and be re-inboxed.
///  2. **File freshness** — only files CREATED after the previous watermark
///     count (APFS birthtime, which survives the `synchronize_flags` flag
///     renames that churn mtime/ctime). This protects HISTORICAL tag-only
///     archived mail — file still in INBOX, no marker because it predates
///     the marker — whose lastmod gets bumped by unrelated passes (vault
///     hardlinks, screening re-runs, the attachment/event backfills).
///  3. **Physical inbox-folder paths only** — a fresh file under
///     `~/Mail/Vault/**` (BACKUPS-IMPL.md) or in All Mail/Archive never
///     counts; only `<acct>/INBOX/{cur,new}` copies do.
///
/// Spam/deleted stay excluded the cheap way: the candidate query deliberately
/// never names either tag, so the config's `exclude_tags` hides them
/// (a trashed or spam-filed message must not be adopted back).
@MainActor
final class InboxAdoptionEngine {

    struct Hooks {
        /// `FolderStore.inboxFolderClause()` — OR'd `folder:` terms for every
        /// account's INBOX. Empty when no accounts are configured.
        var inboxFolderClause: @MainActor () -> String
        /// The marker grace clock (injectable for tests). Only the grace uses
        /// it: the watermark date stays on the wall clock because guard 2
        /// compares it against real file birthtimes.
        var now: @MainActor () -> Date = { Date() }
    }

    /// The intentional-removal marker (guard 1). Stamped by `TriageEngine`'s
    /// tag-only archive and `moveToFolder`; removed by their undo inverses and
    /// by this engine once the message has no inbox-folder file left.
    nonisolated static let unboxedTag = "vireo::unboxed"

    /// Freshness slack (guard 2): the watermark date is recorded AFTER a
    /// reindex, while mbsync may still be delivering files for the NEXT pass —
    /// a file born moments before the stamp must still count as fresh next
    /// pass. Generous on purpose: the slack only weakens the historical-mail
    /// guard, and anything Vireo itself un-inboxed inside the window is
    /// already covered by the marker.
    static let freshnessSlack: TimeInterval = 3600

    private let notmuch: NotmuchClient
    private let hooks: Hooks
    /// Marked messages currently seen with no inbox-folder file → when that
    /// was first seen and how many passes have seen it. In memory on purpose:
    /// a restart only restarts the grace, which errs toward keeping the marker.
    private var markerSightings: [String: MarkerGrace.Sighting] = [:]

    init(notmuch: NotmuchClient, hooks: Hooks) {
        self.notmuch = notmuch
        self.hooks = hooks
    }

    // MARK: - Watermark (UserDefaults, keyed by the DB's incarnation uuid)

    private static let uuidKey = "inboxAdoptDBUUID"
    private static let lastmodKey = "inboxAdoptLastmod"
    private static let dateKey = "inboxAdoptDate"

    private struct Watermark { let uuid: String; let lastmod: Int; let date: Date }

    private func storedWatermark() -> Watermark? {
        let d = AppDefaults.store
        guard let uuid = d.string(forKey: Self.uuidKey),
              let date = d.object(forKey: Self.dateKey) as? Date else { return nil }
        return Watermark(uuid: uuid, lastmod: d.integer(forKey: Self.lastmodKey), date: date)
    }

    private func setWatermark(uuid: String, lastmod: Int, date: Date) {
        let d = AppDefaults.store
        d.set(uuid, forKey: Self.uuidKey)
        d.set(lastmod, forKey: Self.lastmodKey)
        d.set(date, forKey: Self.dateKey)
    }

    // MARK: - The pass

    /// One adoption pass, run from `indexNewMail` after the retag pass.
    /// Returns whether anything was adopted, so a quiet sync still re-queries
    /// the list (the same contract as `SpamPipeline.retagAfterIndex`).
    @discardableResult
    func reconcile() async -> Bool {
        let inboxClause = hooks.inboxFolderClause()
        guard !inboxClause.isEmpty else { return false }
        guard let rev = (try? await notmuch.databaseRevision()) ?? nil else { return false }
        guard let stored = storedWatermark(), stored.uuid == rev.uuid else {
            setWatermark(uuid: rev.uuid, lastmod: rev.revision, date: Date())   // prime — sweep nothing
            return false
        }
        // Marker hygiene runs every pass (idempotent, tag-indexed): once a
        // marked message has had NO inbox-folder file for the whole grace —
        // the queued move landed, or the server expunged the copy — the
        // marker's job is done; clearing it lets a later genuine arrival adopt.
        await clearSettledMarkers(inboxClause: inboxClause)
        guard rev.revision > stored.lastmod else { return false }

        // ONE bulk files() over the whole candidate window — never a per-id
        // loop (a mass re-screen bumps every message's lastmod; the window
        // must survive that with one subprocess, not thousands). The path +
        // birthtime filter below then discards everything that isn't a
        // genuinely fresh INBOX copy, so the storm case costs stats, not
        // notmuch calls.
        let query = Self.candidateQuery(inboxClause: inboxClause,
                                        from: stored.lastmod + 1, to: rev.revision)
        let files = (try? await notmuch.files(matching: query, lane: .background)) ?? []
        setWatermark(uuid: rev.uuid, lastmod: rev.revision, date: Date())

        let fresh = Self.adoptableInboxFiles(files, newerThan: stored.date - Self.freshnessSlack)
        guard !fresh.isEmpty else { return false }

        // File → id via the Message-ID header. A malformed header means
        // notmuch keyed the message under its own synthetic id (see the
        // screening pass's canonical-id note) — the tag write would no-op, so
        // skip those with a log line rather than looping on them.
        var unreadIDs: Set<String> = []
        var seenIDs: Set<String> = []
        for path in fresh {
            guard let mid = MaildirMessage.messageID(fromFile: path) else {
                DebugLog.log("adopt: no parseable Message-ID for fresh inbox copy \(path) — skipped")
                continue
            }
            if MaildirMessage.isUnseen(path) { unreadIDs.insert(mid) } else { seenIDs.insert(mid) }
        }
        seenIDs.subtract(unreadIDs)   // any unseen copy wins the unread call
        for (tags, ids) in [(["inbox", "unread"], Array(unreadIDs)), (["inbox"], Array(seenIDs))] {
            for start in stride(from: 0, to: ids.count, by: 200) {
                let sel = AppState.idSelector(Array(ids[start..<min(start + 200, ids.count)]))
                do { try await notmuch.tag(add: tags, matching: sel, lane: .background) }
                catch { DebugLog.log("adopt: tag write FAILED (\(ids.count) ids): \(error)") }
            }
        }
        let adopted = unreadIDs.count + seenIDs.count
        if adopted > 0 {
            DebugLog.log("adopt: \(adopted) known message(s) gained a fresh INBOX copy — re-inboxed")
        }
        return adopted > 0
    }

    /// Guard 1's self-cleaning, grace-gated. "No INBOX file right now" alone
    /// is not proof the move is done: when a move beats the message's INBOX
    /// copy down (mbsync fetched All Mail first, or the copy was in flight),
    /// clearing at once let that copy arrive unmarked and get re-inboxed.
    /// Exclusions lifted: moved mail can sit in Trash/Spam.
    private func clearSettledMarkers(inboxClause: String) async {
        let selector = "tag:\(Self.unboxedTag) and not (\(inboxClause))"
        guard let eligible = try? await notmuch.unexcludedMessageIDs(matching: selector, lane: .background)
        else { return }
        let step = MarkerGrace.step(markerSightings, eligible: eligible, now: hooks.now())
        markerSightings = step.sightings
        let settled = step.settled
        for start in stride(from: 0, to: settled.count, by: 200) {
            let sel = AppState.idSelector(Array(settled[start..<min(start + 200, settled.count)]))
            try? await notmuch.tag(remove: [Self.unboxedTag],
                                   matching: "\(sel) and (tag:deleted or not tag:deleted)"
                                       + " and (tag:spam or not tag:spam)",
                                   lane: .background)
        }
    }

    // MARK: - Pure helpers (nonisolated — testable directly)

    /// When an `unboxed` marker with no inbox-folder file may be cleared.
    ///
    /// Both bounds must pass. **Time** (`minimumAge`, 15 min = three default
    /// 5-minute sync intervals): IDLE pushes can run passes seconds apart, so a
    /// pass count alone could be spent before the in-flight copy lands (the
    /// field case's INBOX copy came 26 s after the move). **Passes**
    /// (`minimumPasses`, the first sighting plus one more): at least one full
    /// sync must complete after the first sighting, so a long user-set
    /// interval (up to 120 min) can't let wall time alone clear it before the
    /// next sync has had its chance to bring the copy down. An INBOX copy that
    /// does arrive drops the message out of `eligible`, which forgets its
    /// sighting — the grace restarts once that copy is gone too.
    enum MarkerGrace {
        static let minimumAge: TimeInterval = 15 * 60
        static let minimumPasses = 2

        struct Sighting: Equatable, Sendable {
            let firstSeen: Date
            let passes: Int
        }

        /// One pass: `eligible` = marked ids with no inbox-folder file now.
        /// Returns the next sightings (ids no longer eligible are forgotten)
        /// and the ids whose marker may be cleared this pass.
        static func step(_ sightings: [String: Sighting], eligible: [String],
                         now: Date) -> (sightings: [String: Sighting], settled: [String]) {
            var next: [String: Sighting] = [:]
            var settled: [String] = []
            for id in Set(eligible) {
                let seen = sightings[id].map { Sighting(firstSeen: $0.firstSeen, passes: $0.passes + 1) }
                    ?? Sighting(firstSeen: now, passes: 1)
                if seen.passes >= minimumPasses, now.timeIntervalSince(seen.firstSeen) >= minimumAge {
                    settled.append(id)
                } else {
                    next[id] = seen
                }
            }
            return (next, settled.sorted())
        }
    }

    /// The candidate selector: messages notmuch touched inside the revision
    /// window that have an inbox-folder file but no `inbox` tag. Deliberately
    /// does NOT name `deleted`/`spam` (so the config's `exclude_tags` keeps
    /// hiding them); snoozed/fallen/marked are excluded explicitly.
    nonisolated static func candidateQuery(inboxClause: String, from: Int, to: Int) -> String {
        "lastmod:\(from)..\(to) and (\(inboxClause)) and not tag:inbox"
            + " and not tag:snoozed and not tag:\(unboxedTag)"
            + " and not tag:\(FallenEngine.fallenTag)"
    }

    /// `files` narrowed to fresh, physically-in-an-INBOX-folder copies
    /// (guards 2+3). The vault check is belt-and-braces — a Vault path's
    /// folder component can never be exactly "INBOX" — but the rule "vault
    /// arrivals never re-inbox" is load-bearing enough to state directly.
    /// `creationDate` is injectable for tests.
    nonisolated static func adoptableInboxFiles(
        _ files: [String], newerThan cutoff: Date,
        creationDate: (String) -> Date? = MaildirMessage.creationDate
    ) -> [String] {
        let vaultRoot = "\(MbsyncConfig.maildirRoot)/\(VaultKeeper.vaultDirName)/"
        return files.filter { path in
            guard !path.hasPrefix(vaultRoot),
                  let (_, folder) = MaildirMessage.folderLocation(path),
                  folder.caseInsensitiveCompare("INBOX") == .orderedSame,
                  let born = creationDate(path) else { return false }
            return born > cutoff
        }
    }
}

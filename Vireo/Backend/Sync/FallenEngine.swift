import Foundation
import UserNotifications

/// Reconcile → Fallen (BACKUPS.md §2.2), the last step of the post-sync
/// `afterSync` cascade — after the Vault's post-index catch-up pass and the
/// four routing reconciles, so a message mid-transit between Trash/Spam/Inbox
/// this same sync resolves via those first and isn't falsely flagged
/// vault-only.
///
/// **Candidate-sweep design** (BACKUPS-IMPL.md Stage 2 log): querying every
/// message-id's file set on every sync doesn't scale to a 100k-message
/// mailbox. Instead this drives off notmuch's `lastmod` watermark — the same
/// primitive the workflow engine uses (`WorkflowStateStore`/`WorkflowEngine`).
/// `Expunge Near` deleting a message's last non-vault file makes notmuch
/// rewrite that message's file list, which bumps ITS lastmod exactly like a
/// tag write does — so "ids notmuch touched since the last pass" is precisely
/// the candidate set "went vault-only this sync" needs, at the cost of a
/// `files()` check per candidate (a tag-only change from an unrelated
/// reconcile also bumps lastmod and gets swept in as a cheap, harmless
/// no-op). The watermark is a single row in `VaultStore.fallen_state`,
/// keyed by the database's own incarnation uuid so a `notmuch` rebuild resets
/// cleanly instead of comparing revisions across two different databases.
///
/// A tag-only change from an unrelated reconcile (or the tag write THIS
/// engine just made, once `synchronize_flags` renames the vault file to
/// match it) also bumps lastmod and sweeps the same id back in as a
/// candidate — cheap to re-check, but `settle(ids:accountMaildir:)` filters
/// out anything already carrying `vireo::fallen` before logging or
/// mass-loss-counting it, so a re-swept already-fallen id is a true
/// no-op: no repeat log line, no repeat count (2026-07-23 storm fix).
///
/// Priming (no watermark yet, or the uuid changed): record the current
/// revision and sweep NOTHING this tick — the same no-retroactive-storm rule
/// `WorkflowStateStore`/`NestNotifier` use for a fresh watermark. Acceptable
/// here because nothing could have been genuinely vault-only-and-untagged
/// before this feature existed; going forward every pass is correctly
/// incremental.
@MainActor
final class FallenEngine {

    struct Hooks {
        var accounts: @MainActor () -> [Account]
        var bumpInboxVersion: @MainActor () -> Void
        /// The ONE reindex seam (`AppState.reconcileIndex()`) — Restore to
        /// Inbox routes through it after hardlinking, never a private
        /// `notmuch new` (the 0.0.37 lesson). Defaulted to a no-op so the
        /// existing Stage-2 call sites (reconcile-only) don't need updating.
        /// A bulk restore calls this ONCE, when the whole job finishes.
        var reconcileIndex: @MainActor () async -> Void = {}
        /// The per-chunk index pass (`AppState.reindexOnly()`) — still the same
        /// single indexer, minus the full cascade's hygiene / inbox-adoption /
        /// assistant review, which a 200-chunk job would otherwise run 200
        /// times. See `AppState.reindexOnly`'s doc for why that's safe.
        var reindexOnly: @MainActor () async -> Void = {}
        /// Surface a restore failure (UndoModel.showNotice) — mirrors
        /// TriageEngine.Hooks.notifyOpFailed. Defaulted to a no-op for the
        /// same reason.
        var notifyOpFailed: @MainActor (String) -> Void = { _ in }
        /// Bulk-restore progress for the list footer, `nil` when no job is
        /// running. Reported once per chunk (not per message) — at chunk size
        /// 500 that's ~200 updates across a 100k restore, the same order as a
        /// big sync's progress ticks.
        var restoreProgress: @MainActor ((done: Int, total: Int)?) -> Void = { _ in }
        /// N restorable messages belong to accounts no longer configured —
        /// ask the user which account should adopt them (the ruled Phase B
        /// destination picker; ratified 2026-07-24). The ids stay durably
        /// parked in `restore_queue` until `retryOrphanedRestores(destMaildir:)`
        /// or `cancelOrphanedRestores()` answers — so an unanswered prompt
        /// re-offers at the next launch instead of evaporating.
        var promptRestoreDestination: @MainActor (Int) -> Void = { _ in }
    }

    /// The tag Fallen messages carry (BACKUPS.md §2.2). Renamed OUTRIGHT from
    /// 0.0.52's `vireo::purgatory` (owner ruling 2026-07-24 — nestlings fallen
    /// from the nest, and "just rename the whole thing"); `migrateLegacyTag`
    /// retags pre-rename stores once per run, and `NotmuchClient.excluding`
    /// keeps the legacy tag hidden until that has happened.
    nonisolated static let fallenTag = "vireo::fallen"

    /// "More than 50 or 10% of the account, whichever is smaller" (BACKUPS.md §2.2).
    static func massLossThreshold(accountMessageCount: Int) -> Int {
        min(50, accountMessageCount / 10)
    }

    private let notmuch: NotmuchClient
    private let vaultStore: VaultStore
    private let hooks: Hooks

    /// One banner per account per APP RUN (BACKUPS.md §2.2's throttle) — reset
    /// only by relaunch, not by the reconcile loop, so a chatty/flapping
    /// server can't spam Notification Center every sync tick.
    private var bannerPostedThisRun: Set<String> = []

    init(notmuch: NotmuchClient, vaultStore: VaultStore, hooks: Hooks) {
        self.notmuch = notmuch
        self.vaultStore = vaultStore
        self.hooks = hooks
    }

    // MARK: - Legacy tag migration (0.0.52 → 0.0.53 rename)

    /// The tag shipped in 0.0.52 as `vireo::purgatory`; 0.0.53 renamed it to
    /// `vireo::fallen` outright (owner ruling 2026-07-24 — "just rename the
    /// whole thing"). This one-shot retag brings any pre-rename store along.
    /// Checked once per app run (a count query, ~ms), a real write only when
    /// legacy-tagged mail exists — so post-migration stores pay one count per
    /// launch and nothing more. `NotmuchClient.excluding` keeps hiding the
    /// legacy tag as belt-and-braces until this has run.
    private var legacyTagChecked = false
    private static let legacyTag = "vireo::purgatory"

    func migrateLegacyTag() async {
        guard !legacyTagChecked else { return }
        legacyTagChecked = true
        let legacySelector = "tag:\(Self.legacyTag)"
        let n = (try? await notmuch.count(.freeText(legacySelector), lane: .background)) ?? 0
        guard n > 0 else { return }
        try? await notmuch.tag(add: [Self.fallenTag], remove: [Self.legacyTag],
                               matching: legacySelector, lane: .background)
        DebugLog.log("fallen: migrated \(n) message(s) from the legacy \(Self.legacyTag) tag")
        hooks.bumpInboxVersion()
    }

    // MARK: - Condemned snapshot (BACKUPS.md §2.2 — Trash/Spam residents)

    /// Build the "already thrown away" selector from the accounts' trash- and
    /// junk-role folder paths. nil when neither role is configured — then
    /// nothing is condemned and every loss is a real one. Pure/testable.
    nonisolated static func condemnedSelector(trashPaths: [String], junkPaths: [String]) -> String? {
        let paths = trashPaths + junkPaths
        guard !paths.isEmpty else { return nil }
        return paths.map { "folder:\"\($0)\"" }.joined(separator: " or ")
    }

    /// Snapshot which messages are sitting in Trash/Spam RIGHT NOW. Must run
    /// BEFORE mbsync (wired next to the pre-sync vault pass): once the server's
    /// own retention sweep has expunged the local file, the folder is
    /// unknowable — the vault path records where a message was FIRST vaulted,
    /// not where it died, and the `deleted` tag only exists for mail Vireo
    /// itself trashed (measured 2026-07-27: 32 of 60 live Trash messages).
    ///
    /// Named tag exclusions must be LIFTED here — the standard query strips
    /// `deleted`/`spam`, which is precisely the mail this is trying to find
    /// (the same exclusion lift the Junk/Trash views use, QueryBuilder §76).
    func snapshotCondemned(trashPaths: [String], junkPaths: [String]) async {
        guard let selector = Self.condemnedSelector(trashPaths: trashPaths, junkPaths: junkPaths) else {
            // No role paths — which is a COLD folder cache far more often
            // than a user with no trash/junk roles. Keep the previous
            // snapshot instead of wiping it: a stale condemned set only ever
            // contains mail that really was sitting in Trash/Spam, so the
            // worst case is correctly suppressing a purge — whereas an empty
            // set on the first sync of the day turned Gmail's overnight
            // 30-day purges into Fallen (2026-08-10, the 22).
            return
        }
        // No user gesture — background lane, per CLAUDE.md rule #1.
        guard let ids = try? await notmuch.unexcludedMessageIDs(matching: selector) else { return }
        try? await vaultStore.setCondemned(ids)
    }

    // MARK: - Retiring pre-rule Fallen entries (one-shot)

    /// Before the condemned rule (2026-07-27) a Trash/Spam message the server
    /// purged on schedule landed in Fallen like any other loss — Matt's store
    /// had 22 such entries, every one an auto-screened promo Gmail collected 30
    /// days after it hit Trash. Those are noise under the new rule, so they're
    /// untagged once per run.
    ///
    /// Identified by the VAULT PATH's folder segment rather than the condemned
    /// snapshot: these were vaulted while already in Trash, so their recorded
    /// folder is right — and the snapshot can't help retroactively, having not
    /// existed when they died. That the vault path records the FIRST-seen
    /// folder is the reason this can't be the live rule, but it's exactly right
    /// for a backfill over mail that was condemned from the moment Vireo met it.
    ///
    /// Untags only — the vault copies stay, per the same reasoning as `settle`.
    private var retiredCondemnedFallen = false

    func retireCondemnedFallen(trashPaths: [String], junkPaths: [String]) async {
        guard !retiredCondemnedFallen else { return }
        let folders = Set((trashPaths + junkPaths).map { "/\($0)/" })
        // Cold folder cache → retry on a later pass. Latching the one-shot
        // flag BEFORE this guard permanently disarmed the backfill on every
        // launch whose first pass ran before roles resolved (2026-08-10 —
        // which is why the 22 this pass was written for were still there).
        guard !folders.isEmpty else { return }
        retiredCondemnedFallen = true
        let ids = await allFallenIDs()
        guard !ids.isEmpty else { return }
        let sets = (try? await notmuch.fileSets(forMessageIDs: ids, lane: .background)) ?? []
        let stale = sets.filter { _, files in
            files.allSatisfy { path in folders.contains(where: path.contains) }
        }.map(\.id)
        guard !stale.isEmpty else { return }
        for start in stride(from: 0, to: stale.count, by: 200) {
            let chunk = Array(stale[start..<min(start + 200, stale.count)])
            try? await notmuch.tag(remove: [Self.fallenTag],
                                   matching: AppState.idSelector(chunk), lane: .background)
        }
        hooks.bumpInboxVersion()
        DebugLog.log("fallen: retired \(stale.count) pre-rule Trash/Spam entr(ies) — vault copies kept")
    }

    /// Unlink vault files off the main actor (#21); returns once they're gone,
    /// so the sidecar-row delete that follows stays adjacent to the unlink.
    nonisolated static func unlink(_ paths: [String]) async {
        guard !paths.isEmpty else { return }
        await Task.detached(priority: .utility) {
            for path in paths { try? FileManager.default.removeItem(atPath: path) }
        }.value
    }

    /// One reconcile pass.
    func reconcile() async {
        await migrateLegacyTag()
        guard let rev = (try? await notmuch.databaseRevision()) ?? nil else { return }
        guard let stored = try? await vaultStore.fallenWatermark(), stored.dbUUID == rev.uuid else {
            try? await vaultStore.setFallenWatermark(dbUUID: rev.uuid, lastmod: rev.revision)
            return
        }
        guard rev.revision > stored.lastmod else { return }
        let candidates = (try? await notmuch.changedMessageIDs(from: stored.lastmod + 1, to: rev.revision)) ?? []
        try? await vaultStore.setFallenWatermark(dbUUID: rev.uuid, lastmod: rev.revision)
        guard !candidates.isEmpty else { return }

        // Rule 1 (moved, not lost): any non-vault file anywhere → do nothing.
        // Group the survivors by the account whose Vault subtree holds them —
        // the mass-loss threshold and banner are per-account (BACKUPS.md §2.2).
        //
        // Batched via `fileSets` (one `notmuch show` per 200 candidates), not a
        // per-candidate `files` query: a server wipe makes the WHOLE mailbox a
        // candidate in one sync, and the 0.0.53 DR rehearsal measured the
        // per-candidate loop at ~25ms/message — ~40 minutes of sweeping at
        // 100k, versus seconds batched. (`show` doesn't apply tag exclusions,
        // so a candidate carrying `deleted`/`spam` still resolves — the same
        // property the restore path already leans on.) An id notmuch dropped
        // entirely (zero files anywhere) simply isn't in the result, matching
        // the old loop's `!files.isEmpty` skip.
        var vaultOnlyByAccount: [String: [String]] = [:]
        let sets = (try? await notmuch.fileSets(forMessageIDs: candidates, lane: .background)) ?? []
        for (id, files) in sets {
            guard Self.isVaultOnly(files) else { continue }
            guard let acctMaildir = Self.accountMaildir(fromVaultPath: files[0]) else { continue }
            vaultOnlyByAccount[acctMaildir, default: []].append(id)
        }
        guard !vaultOnlyByAccount.isEmpty else { return }

        for (acctMaildir, ids) in vaultOnlyByAccount {
            await settle(ids: ids, accountMaildir: acctMaildir)
        }
    }

    /// Rule 2 (tombstoned → honor) / Rule 3 (otherwise → Fallen), then the
    /// mass-loss banner check, for one account's vault-only candidates.
    private func settle(ids: [String], accountMaildir: String) async {
        // Rule 0 (condemned → expected): the message was sitting in Trash/Spam
        // at the last pre-sync tick, so the server's own retention sweep
        // collecting it is routine housekeeping, not loss. Skipped SILENTLY —
        // no tag, no log line, no mass-loss count (owner ruling 2026-07-27:
        // "we don't want to annoy the user by showing them things that they
        // let sit for 30 days in the trash / spam").
        //
        // The vault copy is deliberately LEFT IN PLACE rather than honored like
        // a tombstone: it costs ~48KB, it is by then the only copy in
        // existence, and deciding when it ages out belongs to the Phase B
        // retention picker (BACKUPS.md §2.5), not to a hardcoded delete on the
        // sync path.
        let condemned = (try? await vaultStore.condemnedIDs(among: ids)) ?? []
        let live = condemned.isEmpty ? ids : ids.filter { !condemned.contains($0) }
        guard !live.isEmpty else { return }

        let tombstoned = (try? await vaultStore.tombstonedIDs(among: live)) ?? []
        var toFallen: [String] = []
        for id in live {
            if tombstoned.contains(id) {
                await honorTombstone(id)
            } else {
                toFallen.append(id)
            }
        }
        guard !toFallen.isEmpty else { return }

        // Idempotency: a candidate re-surfaces here whenever ITS lastmod is
        // bumped for any reason OTHER than newly going vault-only — most
        // commonly `[maildir] synchronize_flags=true` renaming the vault
        // file to match the tag write THIS method just made, which is itself
        // a lastmod-bumping event notmuch picks up on the very next pass. A
        // message already carrying `vireo::fallen` is a no-op to re-tag
        // (its tags don't change), but logging and mass-loss-counting it
        // again on every incidental bump would spam the log and could feed
        // a stale, inflated count into the mass-loss threshold check below —
        // exactly the "storm" symptom this filter exists to prevent. Filter
        // to genuinely new arrivals before doing anything observable.
        let alreadyTagged = (try? await notmuch.messageIDs(
            matching: "\(AppState.idSelector(toFallen)) and tag:\(Self.fallenTag)",
            lane: .background)) ?? []
        let newlyFallen = alreadyTagged.isEmpty ? toFallen : toFallen.filter { !alreadyTagged.contains($0) }
        guard !newlyFallen.isEmpty else { return }

        for start in stride(from: 0, to: newlyFallen.count, by: 200) {
            let chunk = Array(newlyFallen[start..<min(start + 200, newlyFallen.count)])
            let selector = AppState.idSelector(chunk)
            // Named tag lifts no exclusion we need here (the message is
            // vault-only, so a bare id term already resolves it) — background
            // per CLAUDE.md rule #1: this reconcile runs with no user gesture.
            try? await notmuch.tag(add: [Self.fallenTag], remove: ["inbox"], matching: selector, lane: .background)
        }
        hooks.bumpInboxVersion()
        DebugLog.log("fallen: \(newlyFallen.count) message(s) in \(accountMaildir) went vault-only — tagged")

        guard let account = hooks.accounts().first(where: { $0.maildir == accountMaildir }) else { return }
        let total = (try? await notmuch.count(.path(accountMaildir), lane: .background)) ?? 0
        let threshold = Self.massLossThreshold(accountMessageCount: total)
        guard newlyFallen.count > threshold, !bannerPostedThisRun.contains(account.address) else { return }
        bannerPostedThisRun.insert(account.address)
        await Self.postMassLossBanner(account: account.address, count: newlyFallen.count)
    }

    /// Rule 2: the deletion was Vireo-intended — delete the vault copy(ies)
    /// too and drop the tombstone. Never tag `vireo::fallen`.
    private func honorTombstone(_ id: String) async {
        // Current on-disk paths, not the sidecar's stored value (see
        // `hardlinkBackToInbox`'s doc on `synchronize_flags` staleness —
        // discovered during Stage 3, applies equally here).
        if let files = try? await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: id)) {
            await Self.unlink(Self.vaultFiles(among: files))
        }
        try? await vaultStore.deleteVaultRows(forMessageID: id)
        try? await vaultStore.dropTombstones([id])
        DebugLog.log("fallen: honored tombstone for \(id) — vault copy removed, not fallen")
    }

    // MARK: - Restore to Inbox (BACKUPS.md §2.4)

    /// Messages per chunk. Each chunk costs exactly one `notmuch show` (batched
    /// file resolution), one index pass, and one tag write, so this trades index
    /// passes against selector size: at 500 a 100k-message DR restore is ~200
    /// index passes and a ~100KB argv for the tag write — comfortably inside
    /// `ARG_MAX`, where the old unchunked pass would have built a multi-megabyte
    /// selector and simply failed.
    static let restoreChunkSize = 500

    /// Test seam (mirrors `massLossBannerHook` / `VaultStore.databaseURLOverride`):
    /// shrink the chunk so multi-chunk behaviour — the boundary, resume, Stop —
    /// is testable on a handful of fixture messages instead of 500+. nil in
    /// production.
    nonisolated(unsafe) static var restoreChunkSizeOverride: Int?
    private static var effectiveRestoreChunkSize: Int { restoreChunkSizeOverride ?? restoreChunkSize }

    /// A restore job is running — the single-runner guard. A second Restore
    /// gesture mid-job enqueues and returns; the running loop picks the new
    /// ids up on its next chunk.
    private var restoreRunning = false
    /// Read-only seam for the retention sweep (`VaultRetentionSweeper`):
    /// pruning must never run beside a restore — a prune racing
    /// `runRestoreQueue` between its `fileSets` and `hardlinkBack` turns
    /// restores into missingVaultCopy failures. The flag stays private-write.
    var isRestoreRunning: Bool { restoreRunning }
    /// The footer's Stop was pressed. The loop finishes its current chunk and
    /// exits; the queue survives, so Stop and quitting are the same thing.
    private var restoreStopRequested = false

    /// Restore ids to their owning accounts' inboxes. Enqueues durably, then
    /// runs the chunked job (BACKUPS.md §2.4) — the same path whether it's one
    /// right-clicked message or a 100k-message disaster recovery, so the DR flow
    /// is never a second, less-tested code path.
    func restoreToInbox(ids: [String]) async {
        guard !ids.isEmpty else { return }
        try? await vaultStore.enqueueRestore(ids, toOriginal: false)
        await runRestoreQueue()
    }

    /// Restore ids into the folder each was vaulted FROM (the sidecar's
    /// `orig_folder`, recorded by Stage 1 for exactly this) — BACKUPS.md
    /// §2.4's second verb. Same queue, same chunking, same resume; only the
    /// per-row hardlink target differs. An id with no recorded folder falls
    /// back to INBOX rather than failing — a restored-somewhere message beats
    /// a parked one.
    func restoreToOriginalFolder(ids: [String]) async {
        guard !ids.isEmpty else { return }
        try? await vaultStore.enqueueRestore(ids, toOriginal: true)
        await runRestoreQueue()
    }

    /// The destination picker's answer: un-park the orphaned rows onto
    /// `destMaildir` and run them. Each row keeps its own restore MODE.
    func retryOrphanedRestores(destMaildir: String) async {
        let ids = (try? await vaultStore.orphanedRestoreIDs()) ?? []
        guard !ids.isEmpty else { return }
        try? await vaultStore.assignDestinationAndRequeue(ids, destMaildir: destMaildir)
        DebugLog.log("fallen restore: retrying \(ids.count) orphaned message(s) into \(destMaildir)")
        await runRestoreQueue()
    }

    /// The picker's Cancel: drop the parked rows. The messages stay safely in
    /// Fallen (still tagged, vault copies untouched) — cancelling declines
    /// the restore, it doesn't discard anything.
    func cancelOrphanedRestores() async {
        try? await vaultStore.clearFailedRestores(reason: .orphanedAccount)
    }

    /// Launch hook: finish a restore the last session didn't — and re-offer
    /// the destination picker for orphaned rows a previous session parked but
    /// never answered. No-op when the queue is empty (the common case).
    func resumePendingRestore() async {
        let pending = (try? await vaultStore.pendingRestoreCount()) ?? 0
        if pending > 0 {
            DebugLog.log("fallen restore: resuming \(pending) message(s) left from the last session")
            await runRestoreQueue(isResume: true)
            return   // the run itself re-prompts for any orphaned rows
        }
        let orphaned = (try? await vaultStore.orphanedRestoreIDs())?.count ?? 0
        if orphaned > 0 {
            DebugLog.log("fallen restore: \(orphaned) orphaned message(s) still await a destination")
            hooks.promptRestoreDestination(orphaned)
        }
    }

    /// Stop after the current chunk (the footer's Stop button). The queue is
    /// untouched, so the next launch — or the next Restore gesture — picks up
    /// exactly where this left off.
    func stopRestore() {
        guard restoreRunning else { return }
        restoreStopRequested = true
        DebugLog.log("fallen restore: stop requested")
    }

    /// The chunked runner. Drains `restore_queue` a chunk at a time until it's
    /// empty, Stop is pressed, or a chunk makes no progress at all.
    private func runRestoreQueue(isResume: Bool = false) async {
        guard !restoreRunning else { return }
        restoreRunning = true
        restoreStopRequested = false
        defer {
            restoreRunning = false
            restoreStopRequested = false
            hooks.restoreProgress(nil)
        }

        // Resuming: index first. An interrupted run may have hardlinked files it
        // never got to index, and until they're indexed those messages still look
        // vault-only — so without this pass the chunk below would link a SECOND
        // copy and the next sync would push a duplicate to the server. One pass
        // makes the whole job idempotent across a crash or a quit.
        if isResume { await hooks.reindexOnly() }

        var done = 0, indexedAny = false
        var missingCount = 0, orphanedCount = 0
        while !restoreStopRequested {
            let chunk = (try? await vaultStore.pendingRestores(limit: Self.effectiveRestoreChunkSize)) ?? []
            guard !chunk.isEmpty else { break }
            // Recomputed per chunk rather than latched at the start: a Restore
            // gesture DURING a job adds to the queue, and the bar should grow
            // rather than sail past 100%.
            let remaining = (try? await vaultStore.pendingRestoreCount()) ?? chunk.count
            hooks.restoreProgress((done: done, total: done + remaining))

            let result = await restoreChunk(chunk)
            try? await vaultStore.finishRestore(result.restored)
            try? await vaultStore.markRestoreFailed(result.missing, reason: .missingVaultCopy)
            try? await vaultStore.markRestoreFailed(result.orphaned, reason: .orphanedAccount)
            done += result.restored.count
            missingCount += result.missing.count
            orphanedCount += result.orphaned.count
            indexedAny = indexedAny || result.indexed

            // Belt and braces: a chunk that neither restored nor failed anything
            // would loop forever on the same rows. Can't happen (every id lands
            // in one bucket or the other), so treat it as a bug and bail loudly.
            if result.restored.isEmpty && result.missing.isEmpty && result.orphaned.isEmpty {
                DebugLog.warn("fallen restore: chunk of \(chunk.count) made no progress — stopping")
                break
            }
        }
        // One FULL cascade at the end (hygiene, inbox adoption, the assistant) —
        // the per-chunk passes deliberately skipped it. Only when the job
        // actually did work; a no-op run shouldn't churn the whole index.
        if indexedAny || done > 0 { await hooks.reconcileIndex() }

        if done > 0 || missingCount > 0 || orphanedCount > 0 {
            DebugLog.log("fallen restore: \(done) restored, \(missingCount) missing-vault, " +
                         "\(orphanedCount) orphaned-account" + (restoreStopRequested ? " (stopped early)" : ""))
        }
        // Missing vault copies are a dead end: report and clear. Orphaned rows
        // are NOT cleared — they stay parked (durably) behind the destination
        // picker the prompt hook raises; retry/cancel resolves them.
        if missingCount > 0 {
            try? await vaultStore.clearFailedRestores(reason: .missingVaultCopy)
            hooks.notifyOpFailed(Self.missingVaultNotice(count: missingCount))
        }
        if orphanedCount > 0 {
            hooks.promptRestoreDestination(orphanedCount)
        }
    }

    /// The dead-end failure notice (ops never end in silence). Orphaned-account
    /// failures don't get a notice — they get the destination picker, an
    /// actionable flip instead of a dead label (the `spamAction` principle).
    nonisolated static func missingVaultNotice(count: Int) -> String {
        count > 1
            ? "Couldn't restore \(count) messages — their vault copy is missing."
            : "Couldn't restore — the message's vault copy is missing."
    }

    /// One chunk: resolve every id's CURRENT files in a single notmuch call,
    /// hardlink the vault-only ones back into their owning accounts'
    /// `INBOX/new/`, index that batch, and only THEN flip the tags.
    ///
    /// **The order is the point.** Until the hardlink is INDEXED the message is
    /// still vault-only, and `reconcile()` sweeps lastmod-changed vault-only ids
    /// straight back into Fallen — so a tag-flip-first restore is racing the
    /// reconcile for as long as the job runs. Linking and indexing before the
    /// flip means that by the time a message leaves Fallen it demonstrably
    /// isn't vault-only any more, and there is nothing to roll back: an id whose
    /// vault copy can't be resolved simply never gets tagged.
    ///
    /// Never trusts the sidecar's stored `vault_path`: `[maildir]
    /// synchronize_flags=true` renames a message's indexed files — vault copy
    /// included — the moment notmuch reconciles a bare (no `:2,` suffix) vault
    /// filename against the message's tags, so the recorded path can go stale
    /// before this code ever runs. notmuch is the one source of truth for what a
    /// message's files are named RIGHT NOW, the same discipline
    /// `TriageEngine.capturedFiles` uses for live mail. The owning account comes
    /// from the vault path's own `<acctMaildir>` segment — the sidecar's
    /// `orig_folder` names the SOURCE folder, not the account.
    private func restoreChunk(_ rows: [VaultStore.PendingRestore]) async -> (restored: [String], missing: [String], orphaned: [String], indexed: Bool) {
        let ids = rows.map(\.messageID)
        let sets = (try? await notmuch.fileSets(forMessageIDs: ids, lane: .background)) ?? []
        let filesByID = Dictionary(sets.map { ($0.id, $0.files) }, uniquingKeysWith: { a, _ in a })
        // Original-folder rows need the sidecar's recorded source folder; one
        // batched read per chunk, missing entries fall back to INBOX below.
        let wantsOriginal = rows.filter(\.toOriginal).map(\.messageID)
        let origFolders = wantsOriginal.isEmpty
            ? [:] : ((try? await vaultStore.origFolders(forMessageIDs: wantsOriginal)) ?? [:])

        var linkedInbox: [String] = []     // hardlinked, destined for an INBOX
        var linkedElsewhere: [String] = [] // hardlinked into a non-inbox folder
        var alreadyLive: [String] = []     // already had a non-vault file — tag only
        var missing: [String] = []         // no vault file to restore from
        var orphaned: [String] = []        // vault file exists; owning account gone, no dest
        for row in rows {
            let id = row.messageID
            guard let files = filesByID[id], !files.isEmpty else {
                DebugLog.warn("fallen restore: no current file for \(id)")
                missing.append(id)
                continue
            }
            // A non-vault file already exists: an interrupted run linked it, the
            // server handed it back, or another client did. Restored either way —
            // it just still needs its tag flipped. NOT a failure, and NOT a
            // second hardlink (which would become a duplicate on the server).
            guard Self.isVaultOnly(files) else { alreadyLive.append(id); continue }
            let folder = row.toOriginal ? (origFolders[id] ?? "INBOX") : "INBOX"
            switch hardlinkBack(id, vaultFiles: Self.vaultFiles(among: files),
                                folder: folder, destMaildir: row.destMaildir) {
            case .linked:
                if folder == "INBOX" { linkedInbox.append(id) } else { linkedElsewhere.append(id) }
            case .missingVaultCopy: missing.append(id)
            case .orphanedAccount: orphaned.append(id)
            }
        }

        if !(linkedInbox.isEmpty && linkedElsewhere.isEmpty) { await hooks.reindexOnly() }
        let indexed = !(linkedInbox.isEmpty && linkedElsewhere.isEmpty)

        // Two tag flips: inbox-destined mail gains `inbox`; mail restored to
        // its original non-inbox folder must NOT (Archive back to Archive
        // doesn't reappear in the inbox — and inbox hygiene would fight the
        // tag on the next pass anyway). `alreadyLive` rides the inbox write:
        // it only occurs on the inbox path in practice (resume/other-client
        // cases), and hygiene corrects any edge on the next sync tick.
        let inboxSet = linkedInbox + alreadyLive
        if !inboxSet.isEmpty {
            try? await notmuch.tag(add: ["inbox"], remove: [Self.fallenTag],
                                   matching: AppState.idSelector(inboxSet), lane: .background)
        }
        if !linkedElsewhere.isEmpty {
            try? await notmuch.tag(remove: [Self.fallenTag],
                                   matching: AppState.idSelector(linkedElsewhere), lane: .background)
        }
        let restored = inboxSet + linkedElsewhere
        if !restored.isEmpty { hooks.bumpInboxVersion() }
        return (restored, missing, orphaned, indexed)
    }

    /// Why one id's hardlink-back didn't happen (or that it did).
    /// `orphanedAccount` = the vault path names an account maildir no
    /// configured account claims (deleted account, or a maildir renamed
    /// outside Vireo) AND the row carries no user-chosen destination: the
    /// mail is SAFE in the vault, Vireo just has nowhere to put it — the
    /// destination picker resolves it.
    private enum HardlinkOutcome { case linked, missingVaultCopy, orphanedAccount }

    /// Link one id's vault file into `<account>/<folder>/new`, where the
    /// account is the vault path's owner, or the row's `destMaildir` fallback
    /// when no configured account claims it. Synchronous — the caller has
    /// already resolved the file set for the whole chunk.
    private func hardlinkBack(_ id: String, vaultFiles: [String],
                              folder: String, destMaildir: String?) -> HardlinkOutcome {
        guard let vaultPath = vaultFiles.first else {
            DebugLog.warn("fallen restore: no current vault file for \(id)")
            return .missingVaultCopy
        }
        let owner = Self.accountMaildir(fromVaultPath: vaultPath)
            .flatMap { m in hooks.accounts().first { $0.maildir == m } }
        // The fallback must itself resolve to a CONFIGURED account — a stale
        // destination (picked, then that account deleted too) re-parks as
        // orphaned rather than hardlinking into a dead maildir.
        let fallback = destMaildir.flatMap { m in hooks.accounts().first { $0.maildir == m } }
        guard let account = owner ?? fallback else {
            DebugLog.warn("fallen restore: no configured account owns \(id) (vault path \(vaultPath))")
            return .orphanedAccount
        }
        let destDir = "\(MbsyncConfig.maildirRoot)/\(account.maildir)/\(folder)/new"
        do {
            _ = try MaildirMessage.hardlink(from: vaultPath, intoDir: destDir)
            return .linked
        } catch {
            DebugLog.warn("fallen restore: hardlink failed for \(id): \(error.localizedDescription)")
            return .missingVaultCopy
        }
    }

    /// `files` narrowed to whichever live under the Vault root. Pure/testable.
    nonisolated static func vaultFiles(among files: [String]) -> [String] {
        let vaultRoot = "\(MbsyncConfig.maildirRoot)/\(VaultKeeper.vaultDirName)/"
        return files.filter { $0.hasPrefix(vaultRoot) }
    }

    // MARK: - Delete Forever (BACKUPS.md §2.3's escape hatch)

    /// The permanent-delete action FROM Fallen: removes the vault file(s)
    /// + sidecar rows for each id and drops the tag. The standard
    /// confirmation (DESIGN.md) happens at the UI layer before this is
    /// called — this method performs the delete unconditionally. Reindexes
    /// through the same seam as restore so the index stops carrying a
    /// message with zero backing files.
    func deleteForever(ids: [String]) async {
        guard !ids.isEmpty else { return }
        for id in ids {
            // Current on-disk paths, not the (possibly stale — see
            // `hardlinkBackToInbox`'s doc) sidecar value, so a leftover file
            // synchronize_flags renamed after vaulting still gets unlinked.
            if let files = try? await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: id)) {
                await Self.unlink(Self.vaultFiles(among: files))
            }
            try? await vaultStore.deleteVaultRows(forMessageID: id)
        }
        try? await notmuch.tag(remove: [Self.fallenTag], matching: AppState.idSelector(ids), lane: .background)
        hooks.bumpInboxVersion()
        await hooks.reconcileIndex()
        DebugLog.log("fallen: deleted forever — \(ids.count) message(s)")
    }

    /// Every id currently in Fallen — the nest row's "Clear Fallen…" bulk action.
    func allFallenIDs() async -> [String] {
        (try? await notmuch.messageIDs(matching: "tag:\(Self.fallenTag)", lane: .background)) ?? []
    }

    // MARK: - Pure helpers (nonisolated — no actor state needed, testable directly)

    /// Every file lives under the Vault root — the "vault-only" predicate the
    /// reconcile, the restore chunk, and the retention sweep
    /// (`VaultRetentionSweeper`) all share. Pure/testable.
    nonisolated static func isVaultOnly(_ files: [String]) -> Bool {
        let vaultRoot = "\(MbsyncConfig.maildirRoot)/\(VaultKeeper.vaultDirName)/"
        return files.allSatisfy { $0.hasPrefix(vaultRoot) }
    }

    /// The account-maildir path segment from a vault file path
    /// (`<maildirRoot>/Vault/<acctMaildir>/<folder…>/cur/<file>`).
    nonisolated static func accountMaildir(fromVaultPath path: String) -> String? {
        let vaultRoot = "\(MbsyncConfig.maildirRoot)/\(VaultKeeper.vaultDirName)/"
        guard path.hasPrefix(vaultRoot) else { return nil }
        let rest = path.dropFirst(vaultRoot.count)
        return rest.split(separator: "/").first.map(String.init)
    }

    // MARK: - Mass-loss banner (BACKUPS.md §2.2)

    /// Test seam (mirrors `VaultStore.databaseURLOverride`): when set,
    /// intercepts the banner instead of touching `UNUserNotificationCenter`,
    /// so a test can assert "requested once" without a real notification
    /// round-trip. nil in production.
    nonisolated(unsafe) static var massLossBannerHook: (@Sendable (_ account: String, _ count: Int) -> Void)?

    static func postMassLossBanner(account: String, count: Int) async {
        if let hook = massLossBannerHook { hook(account, count); return }
        guard await ReminderStore.ensureAuthorized() else { return }
        let content = UNMutableNotificationContent()
        content.title = "Mail preserved in Fallen"
        content.body = "The server for \(account) no longer has \(count) messages. " +
                       "Vireo preserved them in Fallen — nothing was deleted locally."
        content.interruptionLevel = .active
        content.sound = .default
        let request = UNNotificationRequest(identifier: "fallen-wipe-\(UUID().uuidString)",
                                            content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}

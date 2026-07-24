import Foundation
import UserNotifications

/// Reconcile → Purgatory (BACKUPS.md §2.2), the last step of the post-sync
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
/// no-op). The watermark is a single row in `VaultStore.purgatory_state`,
/// keyed by the database's own incarnation uuid so a `notmuch` rebuild resets
/// cleanly instead of comparing revisions across two different databases.
///
/// A tag-only change from an unrelated reconcile (or the tag write THIS
/// engine just made, once `synchronize_flags` renames the vault file to
/// match it) also bumps lastmod and sweeps the same id back in as a
/// candidate — cheap to re-check, but `settle(ids:accountMaildir:)` filters
/// out anything already carrying `vireo::purgatory` before logging or
/// mass-loss-counting it, so a re-swept already-purgatoried id is a true
/// no-op: no repeat log line, no repeat count (2026-07-23 storm fix).
///
/// Priming (no watermark yet, or the uuid changed): record the current
/// revision and sweep NOTHING this tick — the same no-retroactive-storm rule
/// `WorkflowStateStore`/`NestNotifier` use for a fresh watermark. Acceptable
/// here because nothing could have been genuinely vault-only-and-untagged
/// before this feature existed; going forward every pass is correctly
/// incremental.
@MainActor
final class PurgatoryEngine {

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
    }

    /// The tag Purgatory messages carry (BACKUPS.md §2.2). "Purgatory" is the
    /// working name; a "Fallen" rename is one string away if ever wanted.
    nonisolated static let purgatoryTag = "vireo::purgatory"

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

    /// One reconcile pass.
    func reconcile() async {
        guard let rev = (try? await notmuch.databaseRevision()) ?? nil else { return }
        guard let stored = try? await vaultStore.purgatoryWatermark(), stored.dbUUID == rev.uuid else {
            try? await vaultStore.setPurgatoryWatermark(dbUUID: rev.uuid, lastmod: rev.revision)
            return
        }
        guard rev.revision > stored.lastmod else { return }
        let candidates = (try? await notmuch.changedMessageIDs(from: stored.lastmod + 1, to: rev.revision)) ?? []
        try? await vaultStore.setPurgatoryWatermark(dbUUID: rev.uuid, lastmod: rev.revision)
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

    /// Rule 2 (tombstoned → honor) / Rule 3 (otherwise → Purgatory), then the
    /// mass-loss banner check, for one account's vault-only candidates.
    private func settle(ids: [String], accountMaildir: String) async {
        let tombstoned = (try? await vaultStore.tombstonedIDs(among: ids)) ?? []
        var toPurgatory: [String] = []
        for id in ids {
            if tombstoned.contains(id) {
                await honorTombstone(id)
            } else {
                toPurgatory.append(id)
            }
        }
        guard !toPurgatory.isEmpty else { return }

        // Idempotency: a candidate re-surfaces here whenever ITS lastmod is
        // bumped for any reason OTHER than newly going vault-only — most
        // commonly `[maildir] synchronize_flags=true` renaming the vault
        // file to match the tag write THIS method just made, which is itself
        // a lastmod-bumping event notmuch picks up on the very next pass. A
        // message already carrying `vireo::purgatory` is a no-op to re-tag
        // (its tags don't change), but logging and mass-loss-counting it
        // again on every incidental bump would spam the log and could feed
        // a stale, inflated count into the mass-loss threshold check below —
        // exactly the "storm" symptom this filter exists to prevent. Filter
        // to genuinely new arrivals before doing anything observable.
        let alreadyTagged = (try? await notmuch.messageIDs(
            matching: "\(AppState.idSelector(toPurgatory)) and tag:\(Self.purgatoryTag)",
            lane: .background)) ?? []
        let newlyPurgatoried = alreadyTagged.isEmpty ? toPurgatory : toPurgatory.filter { !alreadyTagged.contains($0) }
        guard !newlyPurgatoried.isEmpty else { return }

        for start in stride(from: 0, to: newlyPurgatoried.count, by: 200) {
            let chunk = Array(newlyPurgatoried[start..<min(start + 200, newlyPurgatoried.count)])
            let selector = AppState.idSelector(chunk)
            // Named tag lifts no exclusion we need here (the message is
            // vault-only, so a bare id term already resolves it) — background
            // per CLAUDE.md rule #1: this reconcile runs with no user gesture.
            try? await notmuch.tag(add: [Self.purgatoryTag], remove: ["inbox"], matching: selector, lane: .background)
        }
        hooks.bumpInboxVersion()
        DebugLog.log("purgatory: \(newlyPurgatoried.count) message(s) in \(accountMaildir) went vault-only — tagged")

        guard let account = hooks.accounts().first(where: { $0.maildir == accountMaildir }) else { return }
        let total = (try? await notmuch.count(.path(accountMaildir), lane: .background)) ?? 0
        let threshold = Self.massLossThreshold(accountMessageCount: total)
        guard newlyPurgatoried.count > threshold, !bannerPostedThisRun.contains(account.address) else { return }
        bannerPostedThisRun.insert(account.address)
        await Self.postMassLossBanner(account: account.address, count: newlyPurgatoried.count)
    }

    /// Rule 2: the deletion was Vireo-intended — delete the vault copy(ies)
    /// too and drop the tombstone. Never tag `vireo::purgatory`.
    private func honorTombstone(_ id: String) async {
        // Current on-disk paths, not the sidecar's stored value (see
        // `hardlinkBackToInbox`'s doc on `synchronize_flags` staleness —
        // discovered during Stage 3, applies equally here).
        if let files = try? await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: id)) {
            for path in Self.vaultFiles(among: files) { try? FileManager.default.removeItem(atPath: path) }
        }
        try? await vaultStore.deleteVaultRows(forMessageID: id)
        try? await vaultStore.dropTombstones([id])
        DebugLog.log("purgatory: honored tombstone for \(id) — vault copy removed, not purgatoried")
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
    /// The footer's Stop was pressed. The loop finishes its current chunk and
    /// exits; the queue survives, so Stop and quitting are the same thing.
    private var restoreStopRequested = false

    /// Restore ids to their owning accounts' inboxes. Enqueues durably, then
    /// runs the chunked job (BACKUPS.md §2.4) — the same path whether it's one
    /// right-clicked message or a 100k-message disaster recovery, so the DR flow
    /// is never a second, less-tested code path.
    func restoreToInbox(ids: [String]) async {
        guard !ids.isEmpty else { return }
        try? await vaultStore.enqueueRestore(ids)
        await runRestoreQueue()
    }

    /// Launch hook: finish a restore the last session didn't. No-op when the
    /// queue is empty, which is the overwhelmingly common case.
    func resumePendingRestore() async {
        let pending = (try? await vaultStore.pendingRestoreCount()) ?? 0
        guard pending > 0 else {
            // Failures parked by a finished job are reported at the time; don't
            // let them linger and make every future launch look like it has work.
            if (try? await vaultStore.failedRestoreCount()) ?? 0 > 0 {
                try? await vaultStore.clearFailedRestores()
            }
            return
        }
        DebugLog.log("purgatory restore: resuming \(pending) message(s) left from the last session")
        await runRestoreQueue(isResume: true)
    }

    /// Stop after the current chunk (the footer's Stop button). The queue is
    /// untouched, so the next launch — or the next Restore gesture — picks up
    /// exactly where this left off.
    func stopRestore() {
        guard restoreRunning else { return }
        restoreStopRequested = true
        DebugLog.log("purgatory restore: stop requested")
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
            let chunk = (try? await vaultStore.pendingRestoreIDs(limit: Self.effectiveRestoreChunkSize)) ?? []
            guard !chunk.isEmpty else { break }
            // Recomputed per chunk rather than latched at the start: a Restore
            // gesture DURING a job adds to the queue, and the bar should grow
            // rather than sail past 100%.
            let remaining = (try? await vaultStore.pendingRestoreCount()) ?? chunk.count
            hooks.restoreProgress((done: done, total: done + remaining))

            let result = await restoreChunk(chunk)
            try? await vaultStore.finishRestore(result.restored)
            try? await vaultStore.markRestoreFailed(result.missing + result.orphaned)
            done += result.restored.count
            missingCount += result.missing.count
            orphanedCount += result.orphaned.count
            indexedAny = indexedAny || result.indexed

            // Belt and braces: a chunk that neither restored nor failed anything
            // would loop forever on the same rows. Can't happen (every id lands
            // in one bucket or the other), so treat it as a bug and bail loudly.
            if result.restored.isEmpty && result.missing.isEmpty && result.orphaned.isEmpty {
                DebugLog.warn("purgatory restore: chunk of \(chunk.count) made no progress — stopping")
                break
            }
        }
        // One FULL cascade at the end (hygiene, inbox adoption, the assistant) —
        // the per-chunk passes deliberately skipped it. Only when the job
        // actually did work; a no-op run shouldn't churn the whole index.
        if indexedAny || done > 0 { await hooks.reconcileIndex() }

        let failedCount = missingCount + orphanedCount
        if done > 0 || failedCount > 0 {
            DebugLog.log("purgatory restore: \(done) restored, \(missingCount) missing-vault, " +
                         "\(orphanedCount) orphaned-account" + (restoreStopRequested ? " (stopped early)" : ""))
        }
        guard failedCount > 0 else { return }
        // Clears ONLY the parked failures — a Stop that left pending work must
        // not lose it (that's what makes Stop equivalent to quitting).
        try? await vaultStore.clearFailedRestores()
        hooks.notifyOpFailed(Self.failureNotice(missing: missingCount, orphaned: orphanedCount))
    }

    /// The end-of-job failure notice, honest about WHY (ops never end in
    /// silence — and the message must not lie: the pre-0.0.53 text blamed a
    /// "missing vault copy" even when the real problem was the owning account
    /// having been removed from Vireo, which points the user at exactly the
    /// wrong fix). Pure/testable. When Phase B grows a "restore to a chosen
    /// account" picker (BACKUPS.md §2.4), the orphaned branch should offer it.
    nonisolated static func failureNotice(missing: Int, orphaned: Int) -> String {
        let total = missing + orphaned
        switch (missing > 0, orphaned > 0) {
        case (true, false):
            return total > 1
                ? "Couldn't restore \(total) messages — their vault copy is missing."
                : "Couldn't restore — the message's vault copy is missing."
        case (false, true):
            return total > 1
                ? "Couldn't restore \(total) messages — they belong to an account that's no longer in Vireo."
                : "Couldn't restore — the message belongs to an account that's no longer in Vireo."
        default:
            return "Couldn't restore \(total) messages — some vault copies are missing, " +
                   "others belong to an account that's no longer in Vireo."
        }
    }

    /// One chunk: resolve every id's CURRENT files in a single notmuch call,
    /// hardlink the vault-only ones back into their owning accounts'
    /// `INBOX/new/`, index that batch, and only THEN flip the tags.
    ///
    /// **The order is the point.** Until the hardlink is INDEXED the message is
    /// still vault-only, and `reconcile()` sweeps lastmod-changed vault-only ids
    /// straight back into Purgatory — so a tag-flip-first restore is racing the
    /// reconcile for as long as the job runs. Linking and indexing before the
    /// flip means that by the time a message leaves Purgatory it demonstrably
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
    private func restoreChunk(_ ids: [String]) async -> (restored: [String], missing: [String], orphaned: [String], indexed: Bool) {
        let sets = (try? await notmuch.fileSets(forMessageIDs: ids, lane: .background)) ?? []
        let filesByID = Dictionary(sets.map { ($0.id, $0.files) }, uniquingKeysWith: { a, _ in a })

        var linked: [String] = []      // hardlinked this pass
        var alreadyLive: [String] = [] // already had a non-vault file — tag only
        var missing: [String] = []     // no vault file to restore from
        var orphaned: [String] = []    // vault file exists; owning account is gone
        for id in ids {
            guard let files = filesByID[id], !files.isEmpty else {
                DebugLog.warn("purgatory restore: no current file for \(id)")
                missing.append(id)
                continue
            }
            // A non-vault file already exists: an interrupted run linked it, the
            // server handed it back, or another client did. Restored either way —
            // it just still needs its tag flipped. NOT a failure, and NOT a
            // second hardlink (which would become a duplicate on the server).
            guard Self.isVaultOnly(files) else { alreadyLive.append(id); continue }
            switch hardlinkBackToInbox(id, vaultFiles: Self.vaultFiles(among: files)) {
            case .linked: linked.append(id)
            case .missingVaultCopy: missing.append(id)
            case .orphanedAccount: orphaned.append(id)
            }
        }

        if !linked.isEmpty { await hooks.reindexOnly() }

        let toTag = linked + alreadyLive
        guard !toTag.isEmpty else { return ([], missing, orphaned, !linked.isEmpty) }
        try? await notmuch.tag(add: ["inbox"], remove: [Self.purgatoryTag],
                               matching: AppState.idSelector(toTag), lane: .background)
        hooks.bumpInboxVersion()
        return (toTag, missing, orphaned, !linked.isEmpty)
    }

    /// Why one id's hardlink-back didn't happen (or that it did) — kept as
    /// distinct reasons so the end-of-job notice can tell the user the truth
    /// (`failureNotice`). `orphanedAccount` = the vault path names an account
    /// maildir no configured account claims: the mail is SAFE in the vault,
    /// Vireo just has nowhere to put it (deleted account, or a maildir
    /// renamed outside Vireo). Phase B's restore-destination picker is the
    /// real fix for that case.
    private enum HardlinkOutcome { case linked, missingVaultCopy, orphanedAccount }

    /// Link one id's vault file into its owning account's `INBOX/new`.
    /// Synchronous — the caller has already resolved the file set for the
    /// whole chunk.
    private func hardlinkBackToInbox(_ id: String, vaultFiles: [String]) -> HardlinkOutcome {
        guard let vaultPath = vaultFiles.first else {
            DebugLog.warn("purgatory restore: no current vault file for \(id)")
            return .missingVaultCopy
        }
        guard let acctMaildir = Self.accountMaildir(fromVaultPath: vaultPath),
              let account = hooks.accounts().first(where: { $0.maildir == acctMaildir }) else {
            DebugLog.warn("purgatory restore: no configured account owns \(id) (vault path \(vaultPath))")
            return .orphanedAccount
        }
        let destDir = "\(MbsyncConfig.maildirRoot)/\(account.maildir)/INBOX/new"
        do {
            _ = try MaildirMessage.hardlink(from: vaultPath, intoDir: destDir)
            return .linked
        } catch {
            DebugLog.warn("purgatory restore: hardlink failed for \(id): \(error.localizedDescription)")
            return .missingVaultCopy
        }
    }

    /// `files` narrowed to whichever live under the Vault root. Pure/testable.
    nonisolated static func vaultFiles(among files: [String]) -> [String] {
        let vaultRoot = "\(MbsyncConfig.maildirRoot)/\(VaultKeeper.vaultDirName)/"
        return files.filter { $0.hasPrefix(vaultRoot) }
    }

    // MARK: - Delete Forever (BACKUPS.md §2.3's escape hatch)

    /// The permanent-delete action FROM Purgatory: removes the vault file(s)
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
                for path in Self.vaultFiles(among: files) { try? FileManager.default.removeItem(atPath: path) }
            }
            try? await vaultStore.deleteVaultRows(forMessageID: id)
        }
        try? await notmuch.tag(remove: [Self.purgatoryTag], matching: AppState.idSelector(ids), lane: .background)
        hooks.bumpInboxVersion()
        await hooks.reconcileIndex()
        DebugLog.log("purgatory: deleted forever — \(ids.count) message(s)")
    }

    /// Every id currently in Purgatory — the nest row's "Clear Purgatory…" bulk action.
    func allPurgatoryIDs() async -> [String] {
        (try? await notmuch.messageIDs(matching: "tag:\(Self.purgatoryTag)", lane: .background)) ?? []
    }

    // MARK: - Pure helpers (nonisolated — no actor state needed, testable directly)

    private nonisolated static func isVaultOnly(_ files: [String]) -> Bool {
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
        content.title = "Mail preserved in Purgatory"
        content.body = "The server for \(account) no longer has \(count) messages. " +
                       "Vireo preserved them in Purgatory — nothing was deleted locally."
        content.interruptionLevel = .active
        content.sound = .default
        let request = UNNotificationRequest(identifier: "purgatory-wipe-\(UUID().uuidString)",
                                            content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}

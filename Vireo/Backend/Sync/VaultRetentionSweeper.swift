import Foundation

/// Vault retention pruning (BACKUPS.md §2.5, Phase B — owner rulings
/// 2026-07-30): once the user picks a horizon ("keep vault-only messages for
/// N years"), this sweep removes vault copies whose sidecar `vaulted_at` is
/// older than the cutoff. Its target population is the INVISIBLE vault-only
/// mail — condemned Trash/Spam residents the server's own retention collected
/// (rule 0 deliberately keeps their bytes "for retention to age out") and
/// pre-rule retired entries. Ruled OUT of the sweep:
///
/// - **Fallen-TAGGED mail never ages out here.** It is visible in the nest,
///   and silently deleting visible mail would break DESIGN.md's
///   never-delete-without-confirmation rule; "Clear Fallen…" / Delete Forever
///   remain the user's explicit exits.
/// - **Anything on the restore queue** (pending mid-job OR parked `failed`
///   rows awaiting the destination picker) — pruning the vault copy behind a
///   queued row destroys mail a restore has promised to deliver.
/// - **Anything with a live file** — deleting a vault link whose message
///   still exists elsewhere is pure churn (the next VaultKeeper pass would
///   re-link it), guarded twice: the fileSets vault-only check per chunk, and
///   a belt-and-braces `st_nlink == 1` stat at unlink time.
///
/// The sweep runs even when `vaultEnabled` is OFF (ruled 2026-07-30):
/// retention governs the existing archive independently of whether new links
/// are being made. It follows `honorTombstone`/`deleteForever`'s deletion
/// discipline exactly — resolve CURRENT files via notmuch (the sidecar's
/// `vault_path` is advisory only; `synchronize_flags` renames vault files),
/// unlink, then drop the sidecar rows immediately (a row left behind for a
/// deleted file poisons `knownInodes()` when APFS reuses the inode — the
/// dead inode would make VaultKeeper silently skip vaulting a future
/// message forever). No tombstones are written and the condemned table is
/// never consulted: this is scheduled housekeeping, not intent tracking.
///
/// **Zero-file row GC runs on EVERY sweep, even under Keep Forever** (ruled
/// 2026-07-30): a sidecar row whose message has no files anywhere (the vault
/// copy vanished outside Vireo) is the same inode-reuse poison, so clearing
/// it is active protection, not hygiene.
///
/// Its own engine, not a method on FallenEngine (DESIGN.md "new logic goes on
/// an engine"; FallenEngine is already ~680 lines) — it borrows FallenEngine's
/// `isRestoreRunning` seam instead of its actor.
@MainActor
final class VaultRetentionSweeper {

    struct Hooks {
        /// `FallenEngine.isRestoreRunning` — the sweep bails (and leaves the
        /// date gate unstamped, so it retries next tick) while a restore job
        /// is draining the queue. Re-checked per chunk: both engines are
        /// MainActor but interleave at every await.
        var isRestoreRunning: @MainActor () -> Bool = { false }
        /// The per-chunk index pass (`AppState.reindexOnly()`) — still the one
        /// indexer, minus the full cascade a many-chunk sweep would otherwise
        /// run per chunk (the runRestoreQueue pattern).
        var reindexOnly: @MainActor () async -> Void = {}
        /// One FULL cascade (`AppState.reconcileIndex()`) after the whole
        /// sweep, so notmuch stops listing the pruned messages' dead paths.
        var reconcileIndex: @MainActor () async -> Void = {}
        /// The Settings picker's value (`AppState.vaultRetentionYears`;
        /// 0 = keep forever, the default).
        var retentionYears: @MainActor () -> Int = { 0 }
    }

    /// `UserDefaults` key for the retention picker (0 = keep forever) —
    /// beside `VaultKeeper.enabledKey`, read by AppState's `@Published`.
    static let retentionYearsKey = "vaultRetentionYears"
    /// Date-gate key: the sweep runs at most daily, from `afterSync`'s full
    /// pass (the `ContactStore.fullScanAtKey` precedent). Stamped only when a
    /// sweep actually ran — a restore-running bail retries next tick.
    static let lastSweepAtKey = "vaultRetentionSweepAt"
    static let sweepInterval: TimeInterval = 24 * 3600
    /// Julian year — close enough for a retention horizon measured in years.
    static let secondsPerYear: TimeInterval = 365.25 * 24 * 3600
    /// Zero-file GC never touches rows younger than this: a row written by
    /// THIS tick's second vault pass is legitimately unindexed until the next
    /// sync's `notmuch new`, and GC'ing it would let the following VaultKeeper
    /// pass hardlink a duplicate vault file (the id+sha dedup row is gone).
    /// One day of extra life for a genuinely dead row is harmless.
    static let zeroFileGCMinAge: TimeInterval = 24 * 3600

    /// Ids per chunk: each chunk costs one `notmuch show` (fileSets batches at
    /// 200 internally, so a bigger chunk buys nothing), one restore-queue
    /// re-read, and at most one `reindexOnly()`.
    static let pruneChunkSize = 200
    /// Test seam (mirrors `FallenEngine.restoreChunkSizeOverride`): shrink the
    /// chunk so multi-chunk behaviour is testable on a handful of fixture
    /// messages. nil in production.
    nonisolated(unsafe) static var pruneChunkSizeOverride: Int?
    private static var effectiveChunkSize: Int { pruneChunkSizeOverride ?? pruneChunkSize }

    private let notmuch: NotmuchClient
    private let vaultStore: VaultStore
    private let hooks: Hooks

    init(notmuch: NotmuchClient, vaultStore: VaultStore, hooks: Hooks) {
        self.notmuch = notmuch
        self.vaultStore = vaultStore
        self.hooks = hooks
    }

    // MARK: - Pure helpers (nonisolated — testable directly)

    /// The prune cutoff for a retention horizon, or nil for Keep Forever.
    nonisolated static func cutoff(retentionYears: Int, now: Date) -> Date? {
        guard retentionYears > 0 else { return nil }
        return now.addingTimeInterval(-Double(retentionYears) * secondsPerYear)
    }

    /// The at-most-daily gate, pure for tests (the UserDefaults read/write
    /// stays in `sweepIfDue`).
    nonisolated static func isSweepDue(lastSweep: Date?, now: Date) -> Bool {
        guard let lastSweep else { return true }
        return now.timeIntervalSince(lastSweep) >= sweepInterval
    }

    /// Up to five sample ids for a log line ("include ids/counts in sweep log
    /// lines" — the deleteForever id-less line is a flagged follow-up).
    nonisolated static func sampleList(_ ids: [String]) -> String {
        guard !ids.isEmpty else { return "" }
        let sample = ids.prefix(5).joined(separator: ", ")
        return " [\(sample)\(ids.count > 5 ? ", …" : "")]"
    }

    // MARK: - Entry points

    /// The wired entry point (`afterSync`'s full pass, after
    /// `fallenEngine.reconcile()`): runs at most daily, stamping the gate
    /// only when the sweep actually ran so a bail retries next tick.
    func sweepIfDue(now: Date = Date()) async {
        let last = AppDefaults.store.object(forKey: Self.lastSweepAtKey) as? Date
        guard Self.isSweepDue(lastSweep: last, now: now) else { return }
        if await sweep(now: now) {
            AppDefaults.store.set(now, forKey: Self.lastSweepAtKey)
        }
    }

    /// One full sweep: zero-file row GC (always), then the age-based prune
    /// (only under a finite retention). Returns whether it ran (false = bailed
    /// because a restore is running). `now` is injected for cutoff math in
    /// tests; production callers take the default.
    @discardableResult
    func sweep(now: Date = Date()) async -> Bool {
        guard !hooks.isRestoreRunning() else {
            DebugLog.log("vault retention: restore running — sweep deferred to the next sync tick")
            return false
        }
        await gcZeroFileRows(now: now)
        guard let cutoff = Self.cutoff(retentionYears: hooks.retentionYears(), now: now) else {
            return true   // Keep Forever: GC only, nothing prunes
        }
        await prune(before: cutoff)
        return true
    }

    // MARK: - Zero-file row GC (always on — inode-reuse protection)

    /// Drop sidecar rows for ids notmuch no longer knows AT ALL (zero files
    /// anywhere — the vault copy vanished outside Vireo and a reindex has
    /// already dropped the message). One `--exclude=false` search for the
    /// whole index beats a per-200 `show` sweep of the entire sidecar, and
    /// "absent from the index" is exactly "has zero files" in notmuch.
    private func gcZeroFileRows(now: Date) async {
        let gcCutoff = now.addingTimeInterval(-Self.zeroFileGCMinAge)
        guard let candidates = try? await vaultStore.messageIDsVaultedBefore(gcCutoff),
              !candidates.isEmpty else { return }
        // No user gesture anywhere on this path — background lane (rule #1).
        guard let indexed = try? await notmuch.unexcludedMessageIDs(matching: "*", lane: .background) else {
            return   // couldn't read the index — never GC on missing evidence
        }
        guard !indexed.isEmpty else {
            // An empty index beside a populated sidecar reads as "index
            // rebuilt / not yet re-populated", not "every vault file
            // vanished" — GC'ing everything on that evidence would wipe the
            // sidecar. Skip; a later pass decides with a real index.
            DebugLog.warn("vault retention: index empty but sidecar has \(candidates.count) id(s) — skipping zero-file GC")
            return
        }
        let indexedSet = Set(indexed)
        let zeroFile = candidates.filter { !indexedSet.contains($0) }
        guard !zeroFile.isEmpty else { return }
        try? await vaultStore.deleteVaultRows(forMessageIDs: zeroFile)
        DebugLog.log("vault retention: GC'd \(zeroFile.count) zero-file sidecar id(s)\(Self.sampleList(zeroFile))")
    }

    // MARK: - The prune

    /// Remove vault copies for ids vaulted before `cutoff`, minus the ruled
    /// exclusions. Per chunk: re-check the restore guard + queue, resolve
    /// CURRENT files via one batched `fileSets` (TOCTOU: mail can come back
    /// between candidate selection and unlink — re-verify vault-only at
    /// delete time, the restoreChunk discipline), unlink, drop rows,
    /// `reindexOnly()`. One `reconcileIndex()` after the whole sweep.
    private func prune(before cutoff: Date) async {
        guard let candidates = try? await vaultStore.messageIDsVaultedBefore(cutoff),
              !candidates.isEmpty else { return }
        // Fallen-tagged mail is EXCLUDED (owner ruling 2026-07-30) — one
        // query for the whole tagged set, not a per-chunk id-selector check
        // (a DR-scale candidate list would build a multi-megabyte selector).
        // Naming the tag is the ONE opt-in `excluding` recognizes.
        guard let fallen = try? await notmuch.messageIDs(
            matching: "tag:\(FallenEngine.fallenTag)", lane: .background) else { return }
        let fallenSet = Set(fallen)
        let work = candidates.filter { !fallenSet.contains($0) }
        guard !work.isEmpty else { return }

        var prunedCount = 0, gcCount = 0, sharedSkips = 0
        var indexedAny = false
        let chunkSize = Self.effectiveChunkSize
        for start in stride(from: 0, to: work.count, by: chunkSize) {
            // A restore can start at any await above — never race it (its
            // fileSets→hardlinkBack window turns pruned ids into
            // missingVaultCopy failures). The rest keeps until next tick.
            guard !hooks.isRestoreRunning() else {
                DebugLog.log("vault retention: restore started mid-sweep — stopping after \(prunedCount) pruned")
                break
            }
            // Re-read the queue per chunk for the same reason: a Restore
            // gesture mid-sweep enqueues ids this pass must now leave alone.
            let queued = Set((try? await vaultStore.allRestoreQueueIDs()) ?? [])
            let chunk = work[start..<min(start + chunkSize, work.count)]
                .filter { !queued.contains($0) }
            guard !chunk.isEmpty else { continue }
            // excludeHidden: false — the prune's PRIMARY population (condemned
            // Trash/Spam residents) sits behind search.exclude_tags; with
            // excludes on, `show` omits them and they'd be misrouted to
            // rows-only GC (files orphaned forever, ledger rows deleted).
            guard let sets = try? await notmuch.fileSets(forMessageIDs: Array(chunk),
                                                         lane: .background,
                                                         excludeHidden: false) else { continue }

            // Ids absent from the show have zero files anywhere → sidecar GC
            // only (belt-and-braces beside gcZeroFileRows: an id can go
            // zero-file between the two passes).
            let present = Set(sets.map(\.id))
            var rowsToDelete = chunk.filter { !present.contains($0) }
            gcCount += rowsToDelete.count

            // Stats + unlinks off main (#21): a chunk is up to
            // `effectiveChunkSize` messages' files.
            let outcome = await Task.detached(priority: .utility) { Self.unlinkVaultOnly(sets) }.value
            rowsToDelete += outcome.pruned
            prunedCount += outcome.pruned.count
            sharedSkips += outcome.sharedSkips
            let unlinkedThisChunk = outcome.pruned.count
            if !rowsToDelete.isEmpty {
                try? await vaultStore.deleteVaultRows(forMessageIDs: rowsToDelete)
            }
            if unlinkedThisChunk > 0 {
                await hooks.reindexOnly()
                indexedAny = true
            }
        }
        // One full cascade once the whole job is done (the runRestoreQueue
        // pattern) — without it notmuch keeps listing dead vault paths. No
        // bumpInboxVersion: nothing pruned here was visible anywhere.
        if indexedAny { await hooks.reconcileIndex() }
        if prunedCount > 0 || gcCount > 0 || sharedSkips > 0 {
            DebugLog.log("vault retention: pruned \(prunedCount) message(s) older than cutoff, " +
                         "GC'd \(gcCount) zero-file row set(s), skipped \(sharedSkips) shared-inode id(s)")
        }
    }

    /// For each id: unlink its files when every one is vault-only and
    /// unshared; return the ids pruned and how many were skipped as shared.
    /// Runs off main — it stats and unlinks every file in the chunk.
    nonisolated static func unlinkVaultOnly(_ sets: [(id: String, files: [String])])
        -> (pruned: [String], sharedSkips: Int) {
        var pruned: [String] = [], sharedSkips = 0
        for (id, files) in sets {
            // Re-verified at delete time: any non-vault file → the message
            // came back (server re-download, restore) → not ours to touch.
            guard FallenEngine.isVaultOnly(files) else { continue }
            // Belt and braces: a vault file whose inode has another link
            // is shared with a LIVE maildir file notmuch hasn't told us
            // about yet — skip the whole id, it isn't vault-only.
            // (A failed stat means the file is already gone — nothing to
            // unlink, safe to drop the row.)
            guard !files.contains(where: { (linkCount(ofFileAt: $0) ?? 1) > 1 }) else {
                sharedSkips += 1
                continue
            }
            // Unlink, then rows, adjacent (the honorTombstone/deleteForever
            // template): a surviving row for a deleted file poisons
            // knownInodes() the moment APFS reuses the inode — the caller
            // deletes the rows as soon as this returns.
            for path in files { try? FileManager.default.removeItem(atPath: path) }
            pruned.append(id)
        }
        return (pruned, sharedSkips)
    }

    /// `st_nlink` for one path, nil when the file no longer exists.
    private nonisolated static func linkCount(ofFileAt path: String) -> Int? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return Int(st.st_nlink)
    }
}

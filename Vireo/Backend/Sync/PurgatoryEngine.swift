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
        var reconcileIndex: @MainActor () async -> Void = {}
        /// Surface a restore failure (UndoModel.showNotice) — mirrors
        /// TriageEngine.Hooks.notifyOpFailed. Defaulted to a no-op for the
        /// same reason.
        var notifyOpFailed: @MainActor (String) -> Void = { _ in }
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
        var vaultOnlyByAccount: [String: [String]] = [:]
        for id in candidates {
            let selector = NotmuchClient.unexcludedSelector(forMessageID: id)
            guard let files = try? await notmuch.files(matching: selector, lane: .background),
                  !files.isEmpty, Self.isVaultOnly(files) else { continue }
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

    /// Hardlink each id's vault file back into its owning account's
    /// `INBOX/new/`, reindex through the one seam, then flip the tag —
    /// batched (one OR'd selector for the tag write, per
    /// `AppState.idSelector`'s shape), not a per-message notmuch loop.
    ///
    /// UI-first, matching the standing `TriageEngine` verb shape (CLAUDE.md
    /// rule 2): the tag flips NOW so the row leaves Purgatory instantly; the
    /// hardlink+reindex follows. A vault-only message has no live server
    /// copy to fall back on, so a hardlink failure rolls the tag back
    /// (re-tagging `vireo::purgatory`, dropping `inbox`) and surfaces a
    /// failure notice rather than leaving a message silently untagged with
    /// no file anywhere — worse than the trash path's silent-retry, since
    /// there's no reconcile that will ever re-find it.
    func restoreToInbox(ids: [String]) async {
        guard !ids.isEmpty else { return }
        let selector = AppState.idSelector(ids)
        try? await notmuch.tag(add: ["inbox"], remove: [Self.purgatoryTag], matching: selector, lane: .background)
        hooks.bumpInboxVersion()

        var failed: [String] = []
        for id in ids where !(await hardlinkBackToInbox(id)) {
            failed.append(id)
        }
        await hooks.reconcileIndex()

        guard !failed.isEmpty else { return }
        let rollback = AppState.idSelector(failed)
        try? await notmuch.tag(add: [Self.purgatoryTag], remove: ["inbox"], matching: rollback, lane: .background)
        hooks.bumpInboxVersion()
        hooks.notifyOpFailed(failed.count > 1
            ? "Couldn't restore \(failed.count) messages — their vault copy is missing."
            : "Couldn't restore — the message's vault copy is missing.")
    }

    /// One id's hardlink-back: resolve its CURRENT vault file (never the
    /// sidecar's stored `vault_path` verbatim — `[maildir]
    /// synchronize_flags=true` renames a message's indexed files, vault copy
    /// included, the moment notmuch reconciles its bare (no `:2,` suffix)
    /// name against the message's tags, so the recorded path can go stale
    /// before this code ever runs; notmuch itself is the one source of truth
    /// for what a message's files are named RIGHT NOW — same discipline
    /// `TriageEngine.capturedFiles` uses for live mail), the owning account
    /// (from the vault path's own `<acctMaildir>` segment — the sidecar's
    /// `orig_folder` names the SOURCE folder, not the account, and the vault
    /// path prefix is already an unambiguous account key), then link into
    /// `INBOX/new`. `false` on any resolution or filesystem failure.
    private func hardlinkBackToInbox(_ id: String) async -> Bool {
        guard let vaultPath = await currentVaultFile(forMessageID: id) else {
            DebugLog.warn("purgatory restore: no current vault file for \(id)")
            return false
        }
        guard let acctMaildir = Self.accountMaildir(fromVaultPath: vaultPath),
              let account = hooks.accounts().first(where: { $0.maildir == acctMaildir }) else {
            DebugLog.warn("purgatory restore: could not resolve owning account for \(id) (vault path \(vaultPath))")
            return false
        }
        let destDir = "\(MbsyncConfig.maildirRoot)/\(account.maildir)/INBOX/new"
        do {
            _ = try MaildirMessage.hardlink(from: vaultPath, intoDir: destDir)
            return true
        } catch {
            DebugLog.warn("purgatory restore: hardlink failed for \(id): \(error.localizedDescription)")
            return false
        }
    }

    /// The first CURRENT file under the Vault root for `id`, resolved live
    /// via notmuch (the unexcluded selector — a vault-only message still
    /// carries `vireo::purgatory`/possibly `deleted`, both of which the
    /// default query would otherwise hide). See `hardlinkBackToInbox`'s doc
    /// for why this must never be the sidecar's stored path verbatim.
    private func currentVaultFile(forMessageID id: String) async -> String? {
        guard let files = try? await notmuch.files(matching: NotmuchClient.unexcludedSelector(forMessageID: id)) else {
            return nil
        }
        return Self.vaultFiles(among: files).first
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

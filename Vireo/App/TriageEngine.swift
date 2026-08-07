import Foundation
import Combine

/// The triage machinery, extracted from AppState (decomposition cut #3, the
/// big one): every mailbox mutation's CORE — capture, tag, publish, queue,
/// route, reconcile, and the undo inverses. "Mail operations are events"
/// (DESIGN.md) lives here: verbs publish on the shared `mailEvents` bus and
/// enqueue server work on the owned `MailOpQueue`; they never call reactions
/// directly.
///
/// What stays in AppState: the thin public verb WRAPPERS (selector building +
/// list UI state like `optimisticallyRead`), the mail-event subscribers, and
/// the undo() INTENT. The undo STACK + toast live on UndoModel (observed UI
/// state — the Edit menu and the list toast watch the model). The engine
/// records an undo by handing the op to `hooks.pushUndo`; AppState's `undo()`
/// pops from the model and hands ops back to `applyInverse`.
///
/// AppState-free: account/server/auth resolution, folder knowledge, and the
/// sync triggers are injected as `Hooks`; the shared stores (notmuch, the
/// activity log, sender rules) and the event bus come in at init.
@MainActor
final class TriageEngine {

    /// Everything the engine needs from the app. All main-actor.
    struct Hooks {
        var accounts: @MainActor () -> [Account]
        var mailServer: @MainActor (Account) -> MailServer?
        var smtpAuth: @MainActor (Account, MailServer) async throws -> SMTPClient.Auth
        /// Ask the message list to re-query.
        var bumpInboxVersion: @MainActor () -> Void
        /// Fire-and-forget sync (reconciles after a successful re-route).
        var refreshMail: @MainActor () -> Void
        /// A serialized sync Task (the op-queue drain awaits it).
        var sync: @MainActor () -> Task<Void, Never>
        /// The in-flight sync, if any (capturedFiles rides out mid-sync gaps).
        var pendingSync: @MainActor () -> Task<Void, Never>?
        /// `notmuch new` + cache clear + re-query after an orphan purge.
        var reindexAfterPurge: @MainActor () async -> Void
        /// Sender-rule snapshots changed (undo retracted a rule).
        var rebuildSpamFilter: @MainActor () -> Void
        /// Record an operation on the (observed) UndoModel stack.
        var pushUndo: @MainActor (UndoableOperation) -> Void
        /// Surface a user-visible failure notice (UndoModel.showNotice) — a
        /// user-sourced op whose capture resolves nothing must say so, never
        /// end in silence.
        var notifyOpFailed: @MainActor (String) -> Void
    }

    private let notmuch: NotmuchClient
    private let llmActivity: LLMActivityLog
    private let senderRules: SenderRuleStore
    private let folders: FolderStore
    private let mailEvents: PassthroughSubject<MailEvent, Never>
    private let hooks: Hooks

    init(notmuch: NotmuchClient, llmActivity: LLMActivityLog,
         senderRules: SenderRuleStore, folders: FolderStore,
         mailEvents: PassthroughSubject<MailEvent, Never>, hooks: Hooks) {
        self.notmuch = notmuch
        self.llmActivity = llmActivity
        self.senderRules = senderRules
        self.folders = folders
        self.mailEvents = mailEvents
        self.hooks = hooks
    }

    // MARK: - Capture

    /// Resolve a selector's maildir files, riding out the mid-sync window where a
    /// message briefly has NO local file (its old copy expunged, its moved/restored
    /// copy not yet pulled down — e.g. delete → undo → delete again within one drain
    /// cycle). An empty capture during a sync isn't "nothing to do": wait for the
    /// chain to settle and look again, so the op (and its undo record) can't be
    /// silently lost. (Field bug 2026-07-07: the second delete no-op'd entirely.)
    ///
    /// `retryViaSyncChain: false` is for callers running INSIDE the sync chain
    /// (the pre-render workflow sweep in `indexNewMail`): awaiting the chain from
    /// within its own task deadlocks it forever, so those callers take the empty
    /// capture as-is and let the op no-op (the async pass covers it).
    private func capturedFiles(matching selector: String,
                               retryViaSyncChain: Bool = true) async -> [String] {
        let files = (try? await notmuch.files(matching: selector)) ?? []
        if !files.isEmpty { return files }
        guard retryViaSyncChain, let chain = hooks.pendingSync() else { return files }
        DebugLog.log("ops: no files for \(selector) — waiting for the sync chain, then retrying capture")
        _ = await chain.value
        return (try? await notmuch.files(matching: selector)) ?? []
    }

    /// Publish an outcome for whatever `selector` currently matches (the
    /// tag-only archive path, where nothing is captured for a server move).
    private func publishOutcome(_ kind: MailEvent.Outcome.Kind, matching selector: String,
                                source: MailEventSource = .user) {
        Task {
            let files = (try? await notmuch.files(matching: selector)) ?? []
            mailEvents.send(.outcome(.init(kind: kind,
                                           messageIDs: files.compactMap { MaildirMessage.messageID(fromFile: $0) },
                                           files: files, source: source)))
        }
    }

    // MARK: - The verbs' cores
    //
    // Each core returns its inner Task (@discardableResult): every existing call
    // site stays fire-and-forget, and the workflow sweep — which must commit the
    // tag write BEFORE `inboxVersion` bumps — awaits it. `captureRetry: false`
    // accompanies the sweep (see `capturedFiles`).

    @discardableResult
    func trashWithMove(selector: String, source: MailEventSource = .user,
                       captureRetry: Bool = true) -> Task<Void, Never> {
        Task {
            // Capture file locations BEFORE tagging (notmuch still resolves them).
            let files = await capturedFiles(matching: selector, retryViaSyncChain: captureRetry)
            // Same never-silent rule as applySpamLabel: an empty capture after the
            // sync-chain retry means the delete can't take effect — say so.
            if files.isEmpty, source == .user {
                hooks.notifyOpFailed("Couldn't delete — the message isn't where Vireo expected it. It may have been moved or deleted on the server already.")
            }
            // Which of these the user hadn't read yet — undo restores exactly that
            // state (a read message must NOT come back as unread).
            let unreadIDs = (try? await notmuch.messageIDs(matching: "(\(selector)) and tag:unread")) ?? []
            // Resolve ids from the files BEFORE the tag write: removing `unread`
            // makes notmuch's synchronize_flags RENAME the file (`:2,` → `:2,S`),
            // so a post-tag read of the captured path returns nil — the outcome
            // published empty ids and UndoModel rejected the record; trashing
            // UNREAD mail (every workflow-filed arrival) had no ⌘Z.
            let ids = files.compactMap { MaildirMessage.messageID(fromFile: $0) }
            do { try await notmuch.tag(add: ["deleted"], remove: ["inbox", "unread", "restore-pending"], matching: selector) }
            catch { DebugLog.log("trash tag failed (\(selector)): \(error)") }
            hooks.bumpInboxVersion()
            // Publish NOW (the undo log must record before the user can press ⌘Z) —
            // the server move rides the op queue behind us. The Trash folder isn't
            // known yet, so the record carries a resolve-at-execution sentinel; the
            // restore executor re-resolves the account's real Trash the same way
            // the trash executor will.
            mailEvents.send(.outcome(.init(kind: .trashed(destinations: [:]),
                                           messageIDs: ids,
                                           files: files, source: source,
                                           unreadMessageIDs: unreadIDs)))
            await mailOps.enqueue(Self.intents(from: files, kind: .trash))
        }
    }

    /// Restore trashed message(s) to the Inbox — the user-facing un-delete (the
    /// Restore button when you're viewing mail in Trash). Same mechanics as
    /// undoing a delete (⌘Z's `.trash` inverse): un-delete locally and mark the
    /// Trash→INBOX move the server still owes (`restore-pending`, healed by
    /// reconcileRestoreRouting if the queued move races Gmail's visibility), then
    /// clear any assistant "Deleted" strike. The selector NAMES `tag:deleted` so
    /// the capture lifts notmuch's exclusion (a bare id would resolve no files)
    /// and scopes to the deleted copy. Not pushed on the undo stack — restore IS
    /// the inverse of a delete, and re-trashing is one click.
    @discardableResult
    func restoreWithMove(selector: String, source: MailEventSource = .user,
                         captureRetry: Bool = true) -> Task<Void, Never> {
        Task {
            let files = await capturedFiles(matching: selector, retryViaSyncChain: captureRetry)
            // Before the tag write, same as trashWithMove: removing `deleted`
            // drops the maildir T flag and RENAMES the file, stranding the
            // captured path.
            let ids = files.compactMap { MaildirMessage.messageID(fromFile: $0) }
            do { try await notmuch.tag(add: ["inbox", "restore-pending"], remove: ["deleted"], matching: selector) }
            catch { DebugLog.log("restore tag failed (\(selector)): \(error)") }
            hooks.bumpInboxVersion()
            llmActivity.clearOutcome(ids)              // it's back — un-strike the assistant row
            mailEvents.send(.undone(messageIDs: ids))  // the list lifts any optimistic hide
            await mailOps.enqueue(Self.intents(from: files, kind: .restoreFromTrash(to: "INBOX")))
        }
    }

    /// Archive = move to the account's Archive folder when it has one (server move +
    /// undo via `moveToFolder`); otherwise just drop the `inbox` tag (the Gmail-style
    /// archive, which is also the right behavior for servers with no Archive folder).
    /// A multi-account selection is handled per account.
    @discardableResult
    func archiveWithMove(selector: String, source: MailEventSource = .user,
                         captureRetry: Bool = true) -> Task<Void, Never> {
        Task {
            let files = await capturedFiles(matching: selector, retryViaSyncChain: captureRetry)
            let maildirs = Set(files.compactMap { MaildirMessage.folderLocation($0)?.accountMaildir })
            var taggedOnly: [String] = []   // account maildirs with no Archive folder
            for maildir in maildirs {
                guard let account = hooks.accounts().first(where: { $0.maildir == maildir }) else { continue }
                if let archive = folders.archiveMailFolder(for: account) {
                    // Awaited so a caller awaiting THIS task (the sweep) covers the
                    // move path too; fire-and-forget callers see no difference.
                    await moveToFolder(selector: selector, to: archive, source: source).value
                } else {
                    taggedOnly.append(maildir)
                }
            }
            // No files resolved (already gone) → tag-only on the raw selector.
            if maildirs.isEmpty { taggedOnly = [""] }
            for maildir in taggedOnly {
                let sel = maildir.isEmpty ? selector : "(\(selector)) and path:\(maildir)/**"
                publishOutcome(.archived, matching: sel, source: source)
                // `vireo::unboxed`: a tag-only archive leaves the file physically
                // in the INBOX maildir forever — the marker tells the inbox
                // adoption pass this was deliberate, not a fresh arrival.
                try? await notmuch.tag(add: [InboxAdoptionEngine.unboxedTag],
                                       remove: ["inbox"], matching: sel)
            }
            if !taggedOnly.isEmpty { hooks.bumpInboxVersion() }
        }
    }

    /// Move the message(s) matching `selector` into `folder`, scoped to that
    /// folder's account (a thread can span accounts; only that account's mail
    /// moves). UI-first (like trash): the `inbox` tag drops NOW so the mail leaves
    /// the Inbox instantly — a background/workflow move has no keypress veil to
    /// hide the row, so without this it lingers until the drain sync. The move is
    /// server-authoritative and rides the op queue; on success the post-sync
    /// `postSyncInboxUntagIDs` re-strips `inbox` once the file physically lands
    /// (notmuch `new` can re-tag the relocated copy), and on FAILURE the executor
    /// rolls the tag back (executeMailIntents) so a rejected move can't strand the
    /// mail out of every view.
    @discardableResult
    func moveToFolder(selector: String, to folder: MailFolder,
                      source: MailEventSource = .user) -> Task<Void, Never> {
        Task {
            let scoped = "(\(selector)) and path:\(folder.accountMaildir)/**"
            guard hooks.accounts().contains(where: { $0.maildir == folder.accountMaildir }) else { return }
            // ONE file query feeds both the IMAP move and the undo capture, so a
            // concurrent reindex can't make them disagree about which messages moved.
            let srcFiles = (try? await notmuch.files(matching: scoped)) ?? []
            let locations: [(folder: String, messageID: String)] = srcFiles.compactMap { path in
                guard let (acct, f) = MaildirMessage.folderLocation(path), acct == folder.accountMaildir,
                      let mid = MaildirMessage.messageID(fromFile: path),
                      f.caseInsensitiveCompare(folder.relativePath) != .orderedSame else { return nil }
                return (f, mid)
            }
            guard !locations.isEmpty else { return }
            // Publish BEFORE the move so the source paths still resolve — the assistant
            // strikes the verdict and the undo log captures the source folders. Scoped to
            // the moving copies only (a thread can span accounts).
            mailEvents.send(.outcome(.init(kind: .moved(destination: folder.relativePath),
                                           messageIDs: locations.map { $0.messageID },
                                           files: srcFiles, source: source)))
            // UI-first: leave the Inbox NOW. The op queue relocates the file behind
            // us; postSyncInboxUntagIDs re-strips `inbox` after the drain sync, and
            // a failed move re-adds it (see executeMailIntents). The `unboxed`
            // marker keeps the adoption pass from re-inboxing the copy that still
            // sits in INBOX until the drain — it self-cleans once the file lands
            // elsewhere. A move INTO an inbox skips the marker so adoption can
            // re-tag the relocated copy when it arrives.
            let marker = folder.common == .inbox ? [] : [InboxAdoptionEngine.unboxedTag]
            try? await notmuch.tag(add: marker, remove: ["inbox"], matching: scoped)
            hooks.bumpInboxVersion()
            await mailOps.enqueue(locations.map {
                MailIntent(accountMaildir: folder.accountMaildir, messageID: $0.messageID,
                           sourceFolder: $0.folder, kind: .moveTo(folder: folder.relativePath))
            })
        }
    }

    /// The mail-state half of a spam decision: capture the files, tag, and relocate.
    /// It does NOT call the reactions directly — it PUBLISHES a `.spamDecision`, and the
    /// listeners (training, assistant sync, future plugins) each do their own thing.
    /// Narrow `selector` to copies NOT living in a trash folder — the
    /// externally-deleted case: another client's delete lands in the server
    /// Trash with no `deleted` tag, so the tag-based guard can't see it. A
    /// not-spam decision on such mail teaches but must not resurrect (owner
    /// ruling 2026-07-22: the assistant only ever files inbox→Spam, so a trash
    /// location is always some other actor's deliberate choice). Pure so the
    /// selector shape is unit-testable.
    nonisolated static func excludingTrashLocated(_ selector: String, trashPaths: [String]) -> String {
        guard !trashPaths.isEmpty else { return selector }
        let clause = trashPaths.map { "folder:\"\($0)\"" }.joined(separator: " or ")
        return "(\(selector)) and not (\(clause))"
    }

    @discardableResult
    func applySpamLabel(selector: String, spam: Bool, reason: String? = nil,
                        source: MailEventSource = .user,
                        captureRetry: Bool = true) -> Task<Void, Never> {
        Task {
            // Capture with exclusions lifted: the message may itself be tag:spam (a
            // rescue from the Spam folder) or tag:deleted (the user trashed it, then
            // clicked "Not spam") — both are notmuch exclude_tags, so a bare
            // selector's `files()` returns nothing and the decision silently skips
            // training AND the server move. Naming the tags disables the exclusion
            // without changing which message matches (see `unexcludedSelector`).
            let files = await capturedFiles(
                matching: "(\(selector)) and (tag:deleted or not tag:deleted) and (tag:spam or not tag:spam)",
                retryViaSyncChain: captureRetry)
            // Nothing resolved even after riding out the sync chain — the message
            // isn't where this selector looks (e.g. another device moved it to
            // Trash and the folder-scoped clause can't see it). The tag writes
            // below will no-op on the same selector, so for a USER gesture this
            // must be said out loud, not swallowed (field find 2026-07-22).
            if files.isEmpty, source == .user {
                hooks.notifyOpFailed("Couldn't mark this \(spam ? "as spam" : "as not spam") — the message isn't in the inbox or Spam anymore. It may have been moved or deleted on the server.")
            }
            // The subset a not-spam rescue MOVES: deleted copies stay in Trash (the
            // ruling above) — whether Vireo trashed them (`tag:deleted`) or another
            // client did (file physically in a trash folder, no tag) — so the
            // server rescue must skip both; `files` still carries them for training.
            // Resolved here, before any tag changes.
            let notDeleted = Self.excludingTrashLocated(
                "(\(selector)) and not tag:deleted", trashPaths: folders.trashFolderPaths())
            let rescueFiles = spam ? files : (try? await notmuch.files(
                matching: "(\(notDeleted)) and (tag:spam or not tag:spam)")) ?? []
            // Tag immediately for instant feedback (mirrors trash/move).
            // `spam-routing` marks a filing VIREO owes the server: the reconcile
            // only re-routes marked files, and the junk mirror clears the marker
            // once the move is observed to have landed. Without it, a Gmail-side
            // "Not spam" is indistinguishable from a failed move and gets re-filed
            // every sync forever.
            if spam {
                // A user filing also resolves any heuristic suspicion — the marker's
                // question ("is this spam?") was just answered.
                try? await notmuch.tag(add: ["spam", "spam-checked", "spam-routing"],
                                       remove: ["inbox", "suspected-spam"], matching: selector)
            } else {
                // Not spam → clear the verdict; TRASHED mail stays trashed (field
                // ruling 2026-07-17, extended 2026-07-22 to external deletes):
                // "Not spam" on a message the user deliberately deleted — from
                // Vireo (`tag:deleted`) or from another client (file in a trash
                // folder, no tag) — means "trust this sender," not "bring it
                // back"; Restore is the explicit un-delete. So `deleted` is
                // untouched and `inbox` returns only to copies that are neither
                // tag-deleted nor trash-located (a buried message with a stray
                // `inbox` tag would fight the trash reconcile / hygiene pass).
                try? await notmuch.tag(add: ["spam-checked"],
                                       remove: ["spam", "spam-routing", "suspected-spam"], matching: selector)
                try? await notmuch.tag(add: ["inbox"], matching: notDeleted)
            }
            // A USER decision is ground truth — set the `llm-reviewed` watermark (+ verdict
            // tags) NOW, synchronously, BEFORE routeSpamFiles triggers a sync → catch-up.
            // Otherwise the catch-up can re-classify a just-rescued message before the
            // async reconcile gets around to tagging it, and re-flag your vet as spam.
            // `llm-user` marks the decision as the USER's: every automatic tag write is
            // guarded by `not tag:llm-user`, so the model can never overturn it.
            if source == .user {
                try? await notmuch.tag(add: ["llm-reviewed", "llm-user", spam ? "llm-spam" : "llm-ham"],
                                       remove: [spam ? "llm-ham" : "llm-spam"], matching: selector)
            }
            hooks.bumpInboxVersion()
            let ids = files.compactMap { MaildirMessage.messageID(fromFile: $0) }
            mailEvents.send(.spamDecision(messageIDs: ids, files: files, isSpam: spam, reason: reason, source: source))
            // The physical move (spam → the account's Spam folder; ham → INBOX)
            // rides the op queue: spam→not-spam on the same message nets to zero
            // network, and a triage burst costs one sync, not one per decision.
            await mailOps.enqueue(Self.intents(from: spam ? files : rescueFiles,
                                               kind: spam ? .routeSpam : .rescueSpam))
        }
    }

    /// Apply a tag edit to a selector, then refresh the list.
    @discardableResult
    func applyTags(add: [String] = [], remove: [String] = [], to selector: String) -> Task<Void, Never> {
        Task {
            do { try await notmuch.tag(add: add, remove: remove, matching: selector) }
            catch { DebugLog.log("tag failed (\(selector)): \(error)") }
            hooks.bumpInboxVersion()
        }
    }

    // MARK: - The op queue (ARCHITECTURE.md layer L2)
    //
    // Every USER-initiated server side effect goes through here as data — never a
    // direct IMAP call or a per-action sync. Reconciles (the post-sync self-heal
    // lane) keep their own direct path: they run serialized after sync completion
    // and own the orphan-purge policy.

    /// The single funnel for user-op server work: serial worker, inverse ops
    /// coalesce away, one sync per drain. Lazy so the closures can capture self.
    private(set) lazy var mailOps = MailOpQueue(
        executor: { [weak self] batch in await self?.executeMailIntents(batch) },
        onDrain: { [weak self] in await self?.mailOpsDrained() })

    /// Undo records for trash carry this instead of a folder: the account's real
    /// Trash is resolved when the restore executes (it may be "[Gmail]/Trash" —
    /// only the server knows), exactly as the trash executor resolves it.
    static let resolveTrashAtExecution = "\u{1}resolve-trash"

    /// Build queue intents from pre-move maildir paths (account + folder + id).
    static func intents(from files: [String], kind: MailIntent.Kind) -> [MailIntent] {
        files.compactMap { path in
            guard let (acct, folder) = MaildirMessage.folderLocation(path),
                  let mid = MaildirMessage.messageID(fromFile: path) else { return nil }
            return MailIntent(accountMaildir: acct, messageID: mid, sourceFolder: folder, kind: kind)
        }
    }

    /// Message-ids whose `inbox` tag drops AFTER the drain sync — a folder move
    /// keeps the message visible in the Inbox until its file has physically
    /// relocated (the pre-queue `moveToFolder` ordering, preserved).
    private var postSyncInboxUntagIDs: [String] = []

    /// The queue's executor: ONE batch (same account × kind × destination) per
    /// call — the only place a user op touches IMAP. Failures log and fall
    /// through: tags already tell the truth locally, and the post-sync
    /// reconciles re-route anything the server didn't hear about.
    private func executeMailIntents(_ batch: [MailIntent]) async {
        guard let first = batch.first else { return }
        guard let account = hooks.accounts().first(where: { $0.maildir == first.accountMaildir }),
              let server = hooks.mailServer(account),
              let auth = try? await hooks.smtpAuth(account, server) else {
            DebugLog.log("ops: batch skipped (\(first.batchKey)) — no account/server/auth")
            return
        }
        let client = IMAPClient(server: server)
        let locations = batch.map { (folder: $0.sourceFolder, messageID: $0.messageID) }
        do {
            switch first.kind {
            case .trash:
                _ = try await client.moveToTrash(locations: locations,
                                                 trashFolder: account.folder(for: .trash),
                                                 username: account.username, auth: auth)
            case .restoreFromTrash(let to):
                // The mail sits in the account's Trash now — resolve it the same
                // way the trash executor did, then move back to the source folder.
                let trash = try await client.trashFolderName(trashFolder: account.folder(for: .trash),
                                                             username: account.username, auth: auth)
                let unresolved = try await client.move(
                    locations: batch.map { (folder: trash, messageID: $0.messageID) },
                    toMailbox: to, username: account.username, auth: auth)
                // Gmail can lag its own trash move — SEARCH finds nothing seconds
                // later and the restore no-ops. Not silent anymore: the
                // restore-pending reconcile finishes the job after the next sync.
                if !unresolved.isEmpty {
                    DebugLog.log("ops: restore found \(unresolved.count) message(s) not yet visible in \(trash) — reconcile will retry")
                }
            case .routeSpam:
                // THE path a user's "Mark as Spam" takes (`routeSpamFiles` is only
                // the reconcile's retry for stranded moves) — so the `$Junk` stamp
                // belongs here first. Field find 2026-08-02: instrumenting only the
                // reconcile meant a normal spam filing never stamped at all.
                let dest = folders.spamFolderName(for: account) ?? "Spam"
                try await client.move(locations: locations, toMailbox: dest,
                                      username: account.username, auth: auth,
                                      stampingJunk: .junk)
            case .rescueSpam:
                try await client.move(locations: locations, toMailbox: "INBOX",
                                      username: account.username, auth: auth,
                                      stampingJunk: .notJunk)
            case .moveTo(let folder):
                try await client.move(locations: locations, toMailbox: folder,
                                      username: account.username, auth: auth)
                postSyncInboxUntagIDs += batch.map(\.messageID)
            case .moveBack(let from, let to):
                try await client.move(locations: batch.map { (folder: from, messageID: $0.messageID) },
                                      toMailbox: to, username: account.username, auth: auth)
            }
        } catch {
            DebugLog.log("ops: batch failed (\(first.batchKey)): \(error.localizedDescription)")
            // trash/spam self-heal (the post-sync reconciles re-route them), but a
            // folder move does not — the mail stays in the Inbox while a rule or
            // workflow already reported it moved. Never let that pass silently.
            switch first.kind {
            case .moveTo(let folder):
                await NestNotifier.postMoveFailed(count: batch.count, folder: folder,
                                                  account: account.address)
                // Roll back moveToFolder's optimistic Inbox removal — the move
                // didn't happen, so put the mail back where the user still sees it.
                // Background per ARCHITECTURE.md rule 2 — no user gesture: this is
                // the queue worker's failure path (parks before the write gate).
                try? await notmuch.tag(add: ["inbox"], remove: [InboxAdoptionEngine.unboxedTag],
                                       matching: AppState.idSelector(batch.map(\.messageID)),
                                       lane: .background)
                hooks.bumpInboxVersion()
            case .moveBack(_, let folder):
                await NestNotifier.postMoveFailed(count: batch.count, folder: folder,
                                                  account: account.address)
            case .trash, .restoreFromTrash, .routeSpam, .rescueSpam:
                break
            }
        }
    }

    /// After a drain that did real work: ONE sync pulls every move down, then
    /// folder-moved mail drops its `inbox` tag (file now physically elsewhere).
    private func mailOpsDrained() async {
        await hooks.sync().value
        guard !postSyncInboxUntagIDs.isEmpty else { return }
        let ids = postSyncInboxUntagIDs
        postSyncInboxUntagIDs = []
        for start in stride(from: 0, to: ids.count, by: 200) {
            let sel = AppState.idSelector(Array(ids[start..<min(start + 200, ids.count)]))
            // Background per ARCHITECTURE.md rule 2 — no user gesture: post-sync
            // deferred completion, not the click path (parks before the write gate).
            try? await notmuch.tag(remove: ["inbox"], matching: sel, lane: .background)
        }
        hooks.bumpInboxVersion()
    }

    // MARK: - Routing + the post-sync reconciles

    /// Move each file to its account's Spam folder (spam) or INBOX (ham), per
    /// account, via the same Message-ID-resolved IMAP MOVE as move-to-folder.
    /// Every skip/failure is LOGGED — a silent bail here strands mail with a
    /// spam tag the server never hears about (the 2026-07-06 stuck-spam bug);
    /// `reconcileSpamRouting()` retries stranded moves after each sync.
    private func routeSpamFiles(_ files: [String], toSpam: Bool, purgeOrphans: Bool = false) async {
        var byAccount: [String: [(path: String, folder: String, messageID: String)]] = [:]
        for path in files {
            guard let (acct, folder) = MaildirMessage.folderLocation(path),
                  let mid = MaildirMessage.messageID(fromFile: path) else { continue }
            byAccount[acct, default: []].append((path, folder, mid))
        }
        var movedAny = false
        var orphans: [String] = []
        for (maildir, locs) in byAccount {
            guard let account = hooks.accounts().first(where: { $0.maildir == maildir }),
                  let server = hooks.mailServer(account) else {
                DebugLog.log("spam route skipped (\(maildir)): no matching account/server in config")
                continue
            }
            let dest = toSpam ? folders.spamFolderName(for: account) : "INBOX"
            guard let dest, !dest.isEmpty else {
                DebugLog.log("spam route skipped (\(maildir)): no spam folder resolved")
                continue
            }
            let pending = locs.filter { $0.folder.caseInsensitiveCompare(dest) != .orderedSame }
            guard !pending.isEmpty else { continue }
            do {
                let auth = try await hooks.smtpAuth(account, server)
                // Stamp the server's spam keyword as the message moves: the folder
                // move alone is the whole report on Gmail, but Dovecot/Fastmail/
                // Zimbra/Proton read `$Junk`/`$NotJunk` instead. Fail-open inside
                // the client — a server that refuses the keyword still gets the move.
                let unresolved = try await IMAPClient(server: server)
                    .move(locations: pending.map { ($0.folder, $0.messageID) },
                          toMailbox: dest, username: account.username, auth: auth,
                          stampingJunk: toSpam ? .junk : .notJunk)
                if unresolved.count < pending.count { movedAny = true }
                // The server answered and definitively lacks these in their source
                // folder — the local files are stale ghosts (another client moved or
                // expunged the message). Only the RECONCILE lane purges: a user move
                // right after filing could still be racing the server's own move.
                if purgeOrphans {
                    orphans += AppState.orphanPaths(pending: pending, unresolved: unresolved)
                }
            } catch {
                DebugLog.log("spam route failed (\(maildir)→\(dest)): \(error.localizedDescription)")
            }
        }
        if !orphans.isEmpty { await purgeOrphanFiles(orphans) }
        // Pull the server's new state only if something moved — an unconditional
        // refresh here would loop when the server is down (sync → reconcile →
        // failed move → refresh → sync → …).
        if movedAny { hooks.refreshMail() }
    }

    /// Delete stale local maildir files whose server copy is confirmed gone, then
    /// reindex so the ghost leaves the list (mirrors `purgeLocalDraftFiles`).
    /// Local-only by construction: mbsync's Push Gone for a message the server
    /// already lacks is a no-op, and if the server somehow still had a copy in
    /// another folder, that folder's channel is untouched.
    private func purgeOrphanFiles(_ paths: [String]) async {
        var removed = false
        for p in paths where p.hasPrefix("\(MbsyncConfig.maildirRoot)/") {
            if (try? FileManager.default.removeItem(atPath: p)) != nil {
                removed = true
                DebugLog.log("spam reconcile: purged local orphan (no server copy in its folder): \(p)")
            }
        }
        guard removed else { return }
        await hooks.reindexAfterPurge()
    }

    /// Trash-direction sibling of `routeSpamFiles`: move deleted-tagged files that
    /// are still in an inbox folder to the account's Trash, and — when the server
    /// confirms it no longer holds them in their source folder — purge the stale
    /// local file so the reconcile CONVERGES instead of re-queuing every sync.
    ///
    /// This is the fix for the loop the plain queue `.trash` path can't break: that
    /// path calls `moveToTrash`, which returns only the folder name, so an already-
    /// server-trashed message (a local ghost) is invisible to it and lingers in the
    /// inbox tagged `deleted` forever. Here we resolve the trash folder, move with
    /// `move()` (which reports unresolved locations), and treat the unresolved ones —
    /// the messages the server definitively lacks in their source folder — as orphans
    /// to purge. Only the RECONCILE lane purges; a live user delete uses the queue.
    private func routeTrashFiles(_ files: [String], purgeOrphans: Bool = false) async {
        var byAccount: [String: [(path: String, folder: String, messageID: String)]] = [:]
        for path in files {
            guard let (acct, folder) = MaildirMessage.folderLocation(path),
                  let mid = MaildirMessage.messageID(fromFile: path) else { continue }
            byAccount[acct, default: []].append((path, folder, mid))
        }
        var movedAny = false
        var orphans: [String] = []
        for (maildir, locs) in byAccount {
            guard let account = hooks.accounts().first(where: { $0.maildir == maildir }),
                  let server = hooks.mailServer(account) else {
                DebugLog.log("trash route skipped (\(maildir)): no matching account/server in config")
                continue
            }
            do {
                let auth = try await hooks.smtpAuth(account, server)
                let client = IMAPClient(server: server)
                let trash = try await client.trashFolderName(trashFolder: account.folder(for: .trash),
                                                             username: account.username, auth: auth)
                // A copy already physically in Trash is where it belongs — only move
                // files that aren't in the destination folder.
                let pending = locs.filter { $0.folder.caseInsensitiveCompare(trash) != .orderedSame }
                guard !pending.isEmpty else { continue }
                let unresolved = try await client.move(locations: pending.map { ($0.folder, $0.messageID) },
                                                       toMailbox: trash, username: account.username, auth: auth)
                if unresolved.count < pending.count { movedAny = true }
                if purgeOrphans {
                    orphans += AppState.orphanPaths(pending: pending, unresolved: unresolved)
                }
            } catch {
                DebugLog.log("trash route failed (\(maildir)): \(error.localizedDescription)")
            }
        }
        if !orphans.isEmpty { await purgeOrphanFiles(orphans) }
        // Pull the server's new state only if something moved — an unconditional
        // refresh would loop when the server is down (same guard as routeSpamFiles).
        if movedAny { hooks.refreshMail() }
    }

    /// Heal spam moves that never reached the server (network flap, crash, or the
    /// pre-0.0.26 silent connect hang): any message whose tags say spam but whose
    /// file still sits in an INBOX folder gets re-routed after each sync. No-ops
    /// when everything is where its tag says.
    ///
    /// Attempts are CAPPED per file per app run: a stale local file whose server
    /// copy is already gone makes the move a permanent no-op (nothing to resolve
    /// by Message-ID), and without the cap it would retry every sync forever.
    /// Transient failures still get several retries, and the counter resets on
    /// relaunch so nothing is ever permanently abandoned.
    private var spamReconcileAttempts: [String: Int] = [:]
    private static let spamReconcileMaxAttempts = 3

    // MARK: Stranded-routing selectors (pure query builders, pinned by tests)

    /// Selector for rescued-but-stranded messages — the not-spam mirror of the
    /// stranded-spam query below. A rescue tags `+spam-checked -spam`,
    /// and that pair SURVIVES every retag pass even when the move to INBOX never
    /// lands: hygiene (step 1) only strips `inbox`, and the server mirror
    /// (step 2) skips anything `spam-checked`. So "in a junk folder, checked,
    /// not spam" can only mean a rescue whose move is still owed to the server.
    /// (`deleted` needs no exclusion: files() honors notmuch's exclude_tags.)
    static func strandedRescueSelector(junkPaths: [String]) -> String? {
        guard !junkPaths.isEmpty else { return nil }
        let clause = junkPaths.map { "folder:\"\($0)\"" }.joined(separator: " or ")
        return "(\(clause)) and tag:spam-checked and not tag:spam"
    }

    /// Selector for spam filings VIREO still owes the server: tagged `spam` with
    /// the `spam-routing` marker (set by every local filing, cleared once a
    /// junk-folder copy is observed) and a file still in an INBOX folder. Only
    /// these may be re-routed — a spam-tagged INBOX file WITHOUT the marker is
    /// the opposite situation (see `externalRescueSelector`). Naming `tag:spam`
    /// lifts notmuch's default exclusion.
    static func strandedSpamSelector(inboxClause: String) -> String? {
        guard !inboxClause.isEmpty else { return nil }
        return "tag:spam and tag:spam-routing and (\(inboxClause))"
    }

    /// Selector for external rescues: a spam-tagged message whose file is back in
    /// an INBOX folder with NO pending Vireo move can only have been put there by
    /// the server — someone clicked "Not spam" in another client. The reconcile
    /// honors it (clears `spam`) instead of re-filing; re-filing is the move-it-back
    /// war where every sync re-spams a Gmail rescue forever (2026-07-14 field find).
    static func externalRescueSelector(inboxClause: String) -> String? {
        guard !inboxClause.isEmpty else { return nil }
        return "tag:spam and not tag:spam-routing and (\(inboxClause))"
    }

    /// Selector for user deletes the server never heard about: tagged `deleted`
    /// but the file still sits in an INBOX folder (the trash move failed or the
    /// pre-queue app died first). Naming `tag:deleted` lifts notmuch's default
    /// exclusion, same rule as the spam direction.
    static func strandedTrashSelector(inboxClause: String) -> String? {
        guard !inboxClause.isEmpty else { return nil }
        return "tag:deleted and (\(inboxClause))"
    }

    /// Selector for undone-trash restores the server still owes: the undo tagged
    /// `restore-pending`, hygiene clears it once the file leaves Trash — so
    /// "in a trash folder AND restore-pending" is precisely an unlanded restore.
    /// (Externally-trashed mail never carries the tag, so it is never touched.)
    static func strandedRestoreSelector(trashPaths: [String]) -> String? {
        guard !trashPaths.isEmpty else { return nil }
        let clause = trashPaths.map { "folder:\"\($0)\"" }.joined(separator: " or ")
        return "(\(clause)) and tag:restore-pending"
    }

    /// One-shot 0.0.63 migration: the tag plan converting a stranded pre-0.63
    /// HEURISTIC filing (tagged spam, move never landed, file still in an INBOX
    /// folder) into the new suspected marker — back in the inbox, visibly
    /// flagged, nothing owed to the server. Pure pin (SuspectedSpamTests).
    nonisolated static let suspectedMigrationPlan =
        (add: ["inbox", "suspected-spam", "spam-checked"], remove: ["spam", "spam-routing"])
    private static let suspectedMigrationKey = "spamSuspectedMigrationV1"

    /// Before 0.0.63 the deterministic pipeline filed spam itself, and a filing
    /// whose IMAP move silently failed (the 3-attempt cap) sat in the local Spam
    /// view forever while the server kept the message in the inbox — the twice-
    /// reported "Vireo's Spam doesn't match Gmail's" class. Heuristics no longer
    /// file, so whatever stranded filings an upgrade finds are converted ONCE to
    /// `suspected-spam` instead of being re-routed. We can't tell a stuck
    /// heuristic filing from a stuck USER filing (same tags), and converting
    /// both is the honest choice: the mail resurfaces visibly marked instead of
    /// silently pretending the server agreed — one click re-files it. Runs
    /// BEFORE the re-route below so the two can't fight; a message whose junk
    /// copy already landed (mid-move, Gmail expunge lag) is skipped, same check
    /// as `honorExternalSpamRescues`.
    private func migrateStrandedFilingsToSuspected(stranded: String) async {
        guard !UserDefaults.standard.bool(forKey: Self.suspectedMigrationKey) else { return }
        let candidates = (try? await notmuch.files(matching: stranded, lane: .background)) ?? []
        guard !candidates.isEmpty else {
            UserDefaults.standard.set(true, forKey: Self.suspectedMigrationKey)
            return
        }
        var junkResident: Set<String> = []
        let junk = folders.junkFolderPaths()
        if !junk.isEmpty {
            let jq = junk.map { "folder:\"\($0)\"" }.joined(separator: " or ")
            junkResident = Set((try? await notmuch.messageIDs(
                matching: "tag:spam and (\(jq))", lane: .background)) ?? [])
        }
        let ids = Array(Set(candidates.compactMap { MaildirMessage.messageID(fromFile: $0) })
            .subtracting(junkResident))
        var allWritesLanded = true
        for start in stride(from: 0, to: ids.count, by: 200) {
            let chunk = Array(ids[start..<min(start + 200, ids.count)])
            do {
                // Name tag:spam so notmuch's exclude_tags can't hide the very
                // messages this exists to convert.
                try await notmuch.tag(add: Self.suspectedMigrationPlan.add,
                                      remove: Self.suspectedMigrationPlan.remove,
                                      matching: "\(AppState.idSelector(chunk)) and tag:spam",
                                      lane: .background)
            } catch {
                allWritesLanded = false
                DebugLog.log("spam migrate: suspected conversion write FAILED: \(error)")
            }
        }
        // Stamp only when every write landed — a crash/failure mid-pass retries
        // next sync (the conversion is idempotent per message).
        if allWritesLanded { UserDefaults.standard.set(true, forKey: Self.suspectedMigrationKey) }
        if !ids.isEmpty {
            DebugLog.log("spam migrate: \(ids.count) stranded filing(s) → suspected-spam (0.0.63)")
            hooks.bumpInboxVersion()
        }
    }

    func reconcileSpamRouting() async {
        let inbox = folders.inboxFolderClause()
        guard let stranded = Self.strandedSpamSelector(inboxClause: inbox) else { return }
        await migrateStrandedFilingsToSuspected(stranded: stranded)
        // Only filings VIREO owes the server (`spam-routing` — set by every local
        // filing, cleared once the junk mirror sees the move landed) may be
        // re-routed. Spam-tagged INBOX files WITHOUT the marker are the server
        // telling US something — handled below, the other direction.
        let stuck = (try? await notmuch.files(matching: stranded, lane: .background)) ?? []
        let eligible = stuck.filter { spamReconcileAttempts[$0, default: 0] < Self.spamReconcileMaxAttempts }
        if !eligible.isEmpty {
            for f in eligible { spamReconcileAttempts[f, default: 0] += 1 }
            DebugLog.log("spam reconcile: \(eligible.count) file(s) tagged spam still in INBOX — re-routing")
            await routeSpamFiles(eligible, toSpam: true, purgeOrphans: true)
        }
        await honorExternalSpamRescues(inboxClause: inbox)
    }

    /// The war-ending half (2026-07-14 field find): a spam-tagged message whose
    /// live file is back in an INBOX folder with NO pending Vireo move can only
    /// have been put there by the server — someone clicked "Not spam" in another
    /// client (the Gmail web UI). Honor the rescue: clear `spam` locally instead
    /// of re-filing. Re-filing is the move-it-back war — each rescue makes a
    /// fresh file, so the per-file attempt cap never converges and every sync
    /// re-spams the message forever. `spam-checked` stays so bogofilter doesn't
    /// immediately re-flag the same message, and the assistant's pending flag
    /// resolves as handled. Deliberately NO ham training and NO sender rule:
    /// the signal is inferred from file location (not a click in our UI), and
    /// pre-marker legacy filings land here once after updating — training on
    /// those would teach bogofilter that real spam is ham.
    private func honorExternalSpamRescues(inboxClause: String) async {
        guard let selector = Self.externalRescueSelector(inboxClause: inboxClause) else { return }
        let candidates = (try? await notmuch.files(matching: selector, lane: .background)) ?? []
        guard !candidates.isEmpty else { return }
        // Mid-move a message briefly has BOTH its junk copy and a stale INBOX copy
        // (Gmail expunge lag). A junk copy means the filing DID land — not a rescue;
        // leave it for a later sync to expunge the stale INBOX file.
        let junk = folders.junkFolderPaths()
        var junkResident: Set<String> = []
        if !junk.isEmpty {
            let jq = junk.map { "folder:\"\($0)\"" }.joined(separator: " or ")
            junkResident = Set((try? await notmuch.messageIDs(
                matching: "tag:spam and not tag:spam-routing and (\(jq))", lane: .background)) ?? [])
        }
        let rescued = Array(Set(candidates.compactMap { MaildirMessage.messageID(fromFile: $0) })
            .subtracting(junkResident))
        guard !rescued.isEmpty else { return }
        DebugLog.log("spam reconcile: honoring \(rescued.count) external rescue(s) — clearing the spam tag instead of re-filing")
        for start in stride(from: 0, to: rescued.count, by: 200) {
            let chunk = Array(rescued[start..<min(start + 200, rescued.count)])
            // Name tag:spam so notmuch's exclude_tags can't hide the very
            // messages this exists to fix.
            try? await notmuch.tag(add: ["inbox", "spam-checked"], remove: ["spam"],
                                   matching: "\(AppState.idSelector(chunk)) and tag:spam", lane: .background)
        }
        for mid in rescued { llmActivity.resolve(messageID: mid, applied: false) }
        hooks.bumpInboxVersion()
    }

    /// The fourth self-heal direction (spam, not-spam, restore, TRASH): complete
    /// deletes whose server move never landed — otherwise the mail is invisible
    /// here but sits unread on every other device forever. Runs after each OK
    /// sync via `routeTrashFiles` (NOT the queue): the queue's `.trash` executor
    /// discards `moveToTrash`'s result and so can never purge a message the server
    /// already trashed, which left such ghosts looping every sync (they re-spun the
    /// per-file attempt cap on each relaunch and never actually cleared). Routing
    /// through `routeTrashFiles` mirrors the other three reconcilers: it purges the
    /// server-confirmed orphans, so the loop CONVERGES. The attempt cap still bounds
    /// transient-failure retries within a run.
    func reconcileTrashRouting() async {
        guard let selector = Self.strandedTrashSelector(inboxClause: folders.inboxFolderClause()) else { return }
        let stuck = (try? await notmuch.files(matching: selector, lane: .background)) ?? []
        let eligible = stuck.filter { spamReconcileAttempts[$0, default: 0] < Self.spamReconcileMaxAttempts }
        guard !eligible.isEmpty else { return }
        for f in eligible { spamReconcileAttempts[f, default: 0] += 1 }
        DebugLog.log("trash reconcile: \(eligible.count) deleted-tagged file(s) still in INBOX — completing the move")
        await routeTrashFiles(eligible, purgeOrphans: true)
    }

    /// Heal undone deletes whose move out of Trash never landed (the restore can
    /// race Gmail's move visibility: SEARCH in Trash finds nothing seconds after
    /// the trash move, and the restore silently no-ops). Runs after each OK sync;
    /// shares the attempt cap; routes to INBOX (hygiene re-pins from the file's
    /// real location afterwards).
    func reconcileRestoreRouting() async {
        let trash = folders.trashFolderPaths()
        guard let selector = Self.strandedRestoreSelector(trashPaths: trash) else { return }
        let stuck = (try? await notmuch.files(matching: selector, lane: .background)) ?? []
        let stranded = MaildirMessage.junkFolderFiles(stuck, junkPaths: trash)   // generic folder-membership filter
        let eligible = stranded.filter { spamReconcileAttempts[$0, default: 0] < Self.spamReconcileMaxAttempts }
        guard !eligible.isEmpty else { return }
        for f in eligible { spamReconcileAttempts[f, default: 0] += 1 }
        DebugLog.log("restore reconcile: \(eligible.count) undone delete(s) still in Trash — re-routing to INBOX")
        await routeSpamFiles(eligible, toSpam: false, purgeOrphans: true)   // toSpam:false = dest INBOX
    }

    /// Heal not-spam rescues that never reached the server — the mirror of
    /// `reconcileSpamRouting()`, closing the gap where "Not Spam" during a
    /// network flap left the file stranded in the server's Spam folder forever
    /// (it vanished from the inbox everywhere, with no retry). Runs after each
    /// OK sync; shares the per-file attempt cap so a local orphan can't loop.
    func reconcileNotSpamRouting() async {
        let junk = folders.junkFolderPaths()
        guard let selector = Self.strandedRescueSelector(junkPaths: junk) else { return }
        let stuck = (try? await notmuch.files(matching: selector, lane: .background)) ?? []
        let stranded = MaildirMessage.junkFolderFiles(stuck, junkPaths: junk)
        let eligible = stranded.filter { spamReconcileAttempts[$0, default: 0] < Self.spamReconcileMaxAttempts }
        guard !eligible.isEmpty else { return }
        for f in eligible { spamReconcileAttempts[f, default: 0] += 1 }
        DebugLog.log("spam reconcile: \(eligible.count) rescued file(s) still in a junk folder — re-routing to INBOX")
        await routeSpamFiles(eligible, toSpam: false, purgeOrphans: true)
    }

    // MARK: - Undo recording + inverses (the stack itself is AppState UI state)

    private func account(forMaildir maildir: String) -> Account? {
        hooks.accounts().first { $0.maildir == maildir }
    }

    /// Source locations from the maildir paths captured before a move.
    private static func locations(from files: [String]) -> [UndoableOperation.Location] {
        files.compactMap { path in
            guard let (acct, folder) = MaildirMessage.folderLocation(path),
                  let mid = MaildirMessage.messageID(fromFile: path) else { return nil }
            return UndoableOperation.Location(accountMaildir: acct, sourceFolder: folder, messageID: mid)
        }
    }

    /// Resolve each account's move-back destination once, on the main actor, into a
    /// `maildir → folder` map. Keeps the `UndoableOperation.moveBacks` grouping pure (it
    /// just does dictionary lookups, no actor-isolated calls).
    private func destinationMap(for locations: [UndoableOperation.Location],
                                _ resolve: (Account) -> String?) -> [String: String] {
        var out: [String: String] = [:]
        for maildir in Set(locations.map(\.accountMaildir)) {
            if let acct = account(forMaildir: maildir), let folder = resolve(acct) { out[maildir] = folder }
        }
        return out
    }

    /// Record a trash / archive / move for undo (mail-event subscriber).
    /// A workflow firing passes its group (runID + label) so the whole batch
    /// coalesces into ONE stack entry — "Undo Workflow …" reverses it all.
    func recordUndoable(outcome o: MailEvent.Outcome,
                        groupID: UUID? = nil, groupLabel: String? = nil) {
        let locations = Self.locations(from: o.files)
        let kind: UndoableOperation.Kind
        let moves: [UndoableOperation.MoveBack]
        var destinationName: String?
        switch o.kind {
        case .archived:
            kind = .archive; moves = []                          // tag-only — nothing to move back
        case .trashed:
            kind = .trash
            // Destination = the account's Trash, resolved when the RESTORE executes
            // (the trash move itself is queued and hasn't run yet either).
            moves = UndoableOperation.moveBacks(locations: locations) { _ in Self.resolveTrashAtExecution }
        case let .moved(destination):
            kind = .move
            destinationName = destination.split(separator: "/").last.map(String.init) ?? destination
            moves = UndoableOperation.moveBacks(locations: locations) { _ in destination }
        }
        hooks.pushUndo(UndoableOperation(id: UUID(), kind: kind, messageIDs: o.messageIDs,
                                         moves: moves, unreadMessageIDs: o.unreadMessageIDs,
                                         destinationName: destinationName,
                                         groupID: groupID, groupLabel: groupLabel))
    }

    /// Record a mark-spam / mark-not-spam for undo. The op moved the mail to Spam (spam)
    /// or INBOX (not-spam); undo moves it back to where it came from and flips the tags.
    func recordUndoableSpam(messageIDs ids: [String], files: [String], isSpam: Bool,
                            groupID: UUID? = nil, groupLabel: String? = nil) {
        let locations = Self.locations(from: files)
        let dest = isSpam
            ? destinationMap(for: locations) { self.folders.spamFolderName(for: $0) }
            : Dictionary(uniqueKeysWithValues: Set(locations.map(\.accountMaildir)).map { ($0, "INBOX") })
        let moves = UndoableOperation.moveBacks(locations: locations) { dest[$0] }
        // The senders this decision RULED (the mail-event subscriber writes the
        // sender rule from the same event) — captured so ⌘Z retracts the rule
        // along with the move; a mis-click must not leave a permanent
        // auto-filing rule behind.
        let ruled = Array(Set(files.compactMap { MailSender.address(file: $0) }))
        hooks.pushUndo(UndoableOperation(id: UUID(), kind: isSpam ? .markSpam : .markNotSpam,
                                         messageIDs: ids, moves: moves, unreadMessageIDs: [], destinationName: nil,
                                         groupID: groupID, groupLabel: groupLabel, ruledSenders: ruled))
    }

    /// Apply an op's inverse: restore the local tags (instant) and replay the server
    /// move-back, then un-strike the assistant log. Reuses the verified IMAP move path
    /// via the queue; never republishes a recordable `mailEvent`, so it isn't re-recorded.
    func applyInverse(_ op: UndoableOperation) async {
        guard !op.messageIDs.isEmpty else { return }
        let sel = AppState.idSelector(op.messageIDs)
        switch op.kind {
        case .trash:
            // `restore-pending` = the server still owes this move OUT of Trash. The
            // post-sync reconcile re-routes any file still in a trash folder with
            // this tag (the restore can race Gmail's own move visibility and
            // silently no-op — field case 2026-07-07); hygiene clears the tag the
            // moment the file lands outside Trash.
            try? await notmuch.tag(add: ["inbox", "restore-pending"], remove: ["deleted"], matching: sel)
            // Restore unread ONLY where it was unread — a read message comes back read.
            if !op.unreadMessageIDs.isEmpty {
                try? await notmuch.tag(add: ["unread"], matching: AppState.idSelector(op.unreadMessageIDs))
            }
            hooks.bumpInboxVersion()
            // Restore rides the queue: if the trash move is still PENDING there,
            // the pair cancels and the network never hears about either.
            await mailOps.enqueue(op.moves.flatMap { m in
                m.messageIDs.map { MailIntent(accountMaildir: m.accountMaildir, messageID: $0,
                                              sourceFolder: m.from, kind: .restoreFromTrash(to: m.to)) }
            })
        case .archive:
            try? await notmuch.tag(add: ["inbox"], remove: [InboxAdoptionEngine.unboxedTag], matching: sel)
            hooks.bumpInboxVersion()
        case .move:
            // Drop the `unboxed` marker NOW so the adoption pass re-inboxes the
            // returning copy when the move-back's file lands in INBOX; for a
            // folder→folder undo the drain sync + inbox hygiene re-pin `inbox`
            // from the file's new physical location as before.
            try? await notmuch.tag(remove: [InboxAdoptionEngine.unboxedTag], matching: sel)
            await mailOps.enqueue(op.moves.flatMap { m in
                m.messageIDs.map { MailIntent(accountMaildir: m.accountMaildir, messageID: $0,
                                              sourceFolder: m.from, kind: .moveBack(from: m.from, to: m.to)) }
            })
        case .markSpam:                                          // undo mark-spam → not spam
            try? await notmuch.tag(add: ["inbox", "spam-checked"], remove: ["spam", "spam-routing"], matching: sel)
            hooks.bumpInboxVersion()
            // rescueSpam is routeSpam's inverse — cancels a still-pending filing.
            await mailOps.enqueue(op.moves.flatMap { m in
                m.messageIDs.map { MailIntent(accountMaildir: m.accountMaildir, messageID: $0,
                                              sourceFolder: m.from, kind: .rescueSpam) }
            })
            retractRules(op, isSpam: true)
        case .markNotSpam:                                       // undo mark-not-spam → spam
            try? await notmuch.tag(add: ["spam", "spam-checked", "spam-routing"], remove: ["inbox"], matching: sel)
            hooks.bumpInboxVersion()
            await mailOps.enqueue(op.moves.flatMap { m in
                m.messageIDs.map { MailIntent(accountMaildir: m.accountMaildir, messageID: $0,
                                              sourceFolder: m.from, kind: .routeSpam) }
            })
            retractRules(op, isSpam: false)
        }
        llmActivity.clearOutcome(op.messageIDs)
        mailEvents.send(.undone(messageIDs: op.messageIDs))
    }

    /// Undo's rule retraction: remove the sender rules this decision wrote —
    /// only while they still say what the decision said (an explicit later
    /// re-ruling in Settings survives the undo of the older gesture).
    private func retractRules(_ op: UndoableOperation, isSpam: Bool) {
        let toRetract = op.ruledSenders.filter { senderRules.rule(for: $0)?.isSpam == isSpam }
        guard !toRetract.isEmpty else { return }
        toRetract.forEach { senderRules.removeRule($0) }
        hooks.rebuildSpamFilter()
    }
}

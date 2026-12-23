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
        /// One account's batch of a post-sync reconcile finished (or was
        /// skipped). Feeds SyncEngine's stall watchdog, so a reconcile working
        /// through many accounts is never mistaken for a stuck one. Defaulted
        /// to a no-op for callers that don't run inside a sync pass.
        var noteReconcileProgress: @MainActor () -> Void = {}
    }

    private let notmuch: NotmuchClient
    private let llmActivity: LLMActivityLog
    private let senderRules: SenderRuleStore
    private let folders: FolderStore
    private let moveRetries: MoveRetryStore
    private let membershipOverlay: FolderMembershipOverlay
    private let mailEvents: PassthroughSubject<MailEvent, Never>
    private let hooks: Hooks

    init(notmuch: NotmuchClient, llmActivity: LLMActivityLog,
         senderRules: SenderRuleStore, folders: FolderStore,
         moveRetries: MoveRetryStore, membershipOverlay: FolderMembershipOverlay,
         mailEvents: PassthroughSubject<MailEvent, Never>, hooks: Hooks) {
        self.notmuch = notmuch
        self.llmActivity = llmActivity
        self.senderRules = senderRules
        self.folders = folders
        self.moveRetries = moveRetries
        self.membershipOverlay = membershipOverlay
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

    // MARK: - Labels (0.0.74)

    /// APPLY a label: the message gains a place without leaving the one it has.
    ///
    /// Same five steps as `moveToFolder` — scope to the account, ONE
    /// `notmuch.files` query feeding both the server op and the undo capture,
    /// publish BEFORE, optimistic local truth, enqueue — with one deliberate
    /// difference that is the whole reason this can't just call it: **no
    /// `inbox` strip and no `vireo::unboxed` marker.** A label does not move
    /// mail out of the inbox, and nothing about the list's contents changes, so
    /// there is no `bumpInboxVersion` either (that would be a free whole-window
    /// invalidation for a change the list cannot show).
    @discardableResult
    func addToFolder(selector: String, folder: MailFolder,
                  source: MailEventSource = .user) -> Task<Void, Never> {
        Task {
            let scoped = "(\(selector)) and path:\(folder.accountMaildir)/**"
            guard hooks.accounts().contains(where: { $0.maildir == folder.accountMaildir }) else { return }
            let files = (try? await notmuch.files(matching: scoped)) ?? []
            // ONE source location per message — a COPY needs exactly one, and
            // offering several would issue redundant commands for one label.
            var locations: [(folder: String, messageID: String)] = []
            var seenIDs: Set<String> = []
            var alreadyLabelled: Set<String> = []
            for path in files {
                guard let (acct, f) = MaildirMessage.folderLocation(path), acct == folder.accountMaildir,
                      let mid = MaildirMessage.messageID(fromFile: path) else { continue }
                if f.caseInsensitiveCompare(folder.relativePath) == .orderedSame {
                    alreadyLabelled.insert(mid)     // the label is already on it
                    continue
                }
                guard seenIDs.insert(mid).inserted else { continue }
                locations.append((f, mid))
            }
            locations.removeAll { alreadyLabelled.contains($0.messageID) }
            guard !locations.isEmpty else {
                // Nothing matched. The label belongs to ONE account, so this is
                // almost always a label picked from a different account than
                // the message lives in — which the menus now prevent, but
                // workflows and MCP can still ask for. Never silently no-op a
                // user gesture (DESIGN: ops never end in silence).
                if source == .user, alreadyLabelled.isEmpty {
                    hooks.notifyOpFailed("“\(folder.display)” is a label in a different account — "
                                         + "a message can only be labelled within its own mailbox.")
                }
                return
            }
            let ids = locations.map(\.messageID)
            mailEvents.send(.outcome(.init(kind: .labeled(label: folder.relativePath),
                                           messageIDs: ids, files: files, source: source)))
            membershipOverlay.add(messageIDs: ids, folder: folder)
            await mailOps.enqueue(locations.map {
                MailIntent(accountMaildir: folder.accountMaildir, messageID: $0.messageID,
                           sourceFolder: $0.folder, kind: .addToFolder(folder: folder.relativePath))
            })
        }
    }

    /// REMOVE a label: expunge the copy living in that one folder.
    ///
    /// **A removal never destroys mail.** Expunging is unrecoverable — no
    /// Trash copy, no undo that can bring bytes back — so when the label holds
    /// the message's ONLY copy, this does not refuse and it does not delete:
    /// it MOVES the message to the account's archive instead. The label still
    /// comes off (the file leaves that folder), the mail survives, and the
    /// whole thing is one ordinary `.moveTo` — already batched, parked,
    /// retried and undoable.
    ///
    /// That mirrors Gmail, where removing a message's last label leaves it in
    /// All Mail rather than putting it back in the inbox. Archive is Vireo's
    /// All Mail; INBOX is the fallback for an account that has no Archive
    /// folder, because somewhere visible beats nowhere.
    ///
    /// The split is decided per MESSAGE at execution time, not by the caller —
    /// which is why list rows and multi-selections can offer this at all
    /// (a `ThreadSummary` carries no filenames and could never answer it).
    @discardableResult
    func removeFromFolder(selector: String, folder: MailFolder,
                     source: MailEventSource = .user) -> Task<Void, Never> {
        Task {
            guard let account = hooks.accounts().first(where: { $0.maildir == folder.accountMaildir })
            else { return }
            // Unscoped by account: the copy count must see EVERY copy,
            // including ones filed under other accounts.
            let allFiles = (try? await notmuch.files(matching: "(\(selector))")) ?? []
            var byMessage: [String: [String]] = [:]
            for path in allFiles {
                guard let mid = MaildirMessage.messageID(fromFile: path) else { continue }
                byMessage[mid, default: []].append(path)
            }
            var unlabel: [String] = []     // has other copies → plain expunge
            var rescue: [String] = []      // only copy → move to the archive
            for (mid, paths) in byMessage {
                let carriesLabel = paths.contains { path in
                    guard let (acct, f) = MaildirMessage.folderLocation(path) else { return false }
                    return acct == folder.accountMaildir
                        && f.caseInsensitiveCompare(folder.relativePath) == .orderedSame
                }
                guard carriesLabel else { continue }       // label isn't on it
                if MessageFolders.locationCount(files: paths) > 1 { unlabel.append(mid) }
                else { rescue.append(mid) }
            }

            if !unlabel.isEmpty {
                mailEvents.send(.outcome(.init(kind: .unlabeled(label: folder.relativePath, movedTo: nil),
                                               messageIDs: unlabel, files: allFiles, source: source)))
                membershipOverlay.remove(messageIDs: unlabel, folder: folder)
                await mailOps.enqueue(unlabel.map {
                    MailIntent(accountMaildir: folder.accountMaildir, messageID: $0,
                               sourceFolder: folder.relativePath,
                               kind: .removeFromFolder(folder: folder.relativePath))
                })
            }

            guard !rescue.isEmpty else { return }
            let destination = rescueDestination(for: account)
            guard destination.relativePath.caseInsensitiveCompare(folder.relativePath) != .orderedSame else {
                // The label IS the archive — there is nowhere safer to put it,
                // and removing it would be a delete. Say so instead.
                DebugLog.log("folders: refusing to empty “\(folder.relativePath)” — it is the archive itself")
                if source == .user {
                    hooks.notifyOpFailed("“\(folder.display)” is the only place \(rescue.count == 1 ? "that message exists" : "those messages exist") — "
                                         + "removing it would delete \(rescue.count == 1 ? "it" : "them") for good. Use Trash instead.")
                }
                return
            }
            DebugLog.log("folders: \(rescue.count) message(s) would lose their last copy — "
                         + "moving to \(destination.relativePath) instead of expunging")
            mailEvents.send(.outcome(.init(kind: .unlabeled(label: folder.relativePath,
                                                            movedTo: destination.relativePath),
                                           messageIDs: rescue, files: allFiles, source: source)))
            membershipOverlay.remove(messageIDs: rescue, folder: folder)
            await mailOps.enqueue(rescue.map {
                MailIntent(accountMaildir: folder.accountMaildir, messageID: $0,
                           sourceFolder: folder.relativePath,
                           kind: .moveTo(folder: destination.relativePath))
            })
        }
    }

    /// Where a message goes when removing its last label would otherwise
    /// destroy it: the account's Archive, or INBOX when it has none.
    ///
    /// `archiveMailFolder` honors the user's per-account role override, so a
    /// custom archive folder is respected. The INBOX fallback is constructed
    /// rather than looked up — every account has one, and a cold folder cache
    /// must not turn a rescue into a refusal.
    private func rescueDestination(for account: Account) -> MailFolder {
        folders.archiveMailFolder(for: account)
            ?? MailFolder.classify(accountMaildir: account.maildir, relativePath: "INBOX")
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
                try? await notmuch.tag(add: Self.userSpamTagPlan.add, remove: Self.userSpamTagPlan.remove,
                                       matching: selector)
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
                try? await notmuch.tag(add: Self.userNotSpamTagPlan.add, remove: Self.userNotSpamTagPlan.remove,
                                       matching: selector)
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
              let server = hooks.mailServer(account) else {
            DebugLog.log("ops: batch skipped (\(first.batchKey)) — no account/server in config")
            return
        }
        guard let auth = try? await hooks.smtpAuth(account, server) else {
            // Auth resolution can fail for NETWORK reasons (an OAuth refresh
            // against a dead link) — treat it like a transport failure so a
            // folder move parks for the post-sync retry instead of vanishing.
            DebugLog.log("ops: batch skipped (\(first.batchKey)) — auth unavailable")
            await settleFailedMoveBatch(batch, account: account, error: nil)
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
            // Labels (0.0.74). A COPY leaves the source copy alone, so — unlike
            // `.moveTo` — there is no `inbox` tag owed afterwards.
            case .addToFolder(let folder):
                try await client.copy(locations: locations, toMailbox: folder,
                                      username: account.username, auth: auth)
            case .removeFromFolder(let folder):
                try await client.removeFrom(mailbox: folder, messageIDs: batch.map(\.messageID),
                                            username: account.username, auth: auth)
            }
            moveRetries.clear(batch)   // a parked move that landed on retry is done
        } catch {
            DebugLog.log("ops: batch failed (\(first.batchKey)): \(error.localizedDescription)")
            await settleFailedMoveBatch(batch, account: account, error: error)
        }
    }

    /// Failed-batch disposition. Trash/spam/restore self-heal via the
    /// tag-based reconciles, but a folder move does not — the mail stays in
    /// the Inbox while a rule or workflow already reported it moved. So a
    /// network-class failure PARKS the intents for the post-sync retry
    /// (MoveRetryStore), and the "Move failed" banner fires only when the
    /// move is abandoned: a permanent refusal (the server answered NO) now,
    /// or the attempt/age cap later (owner ruling 2026-09-05 — banner on
    /// give-up, not on every blip). `error == nil` = auth never resolved,
    /// treated as transient.
    private func settleFailedMoveBatch(_ batch: [MailIntent], account: Account, error: Error?) async {
        guard let first = batch.first else { return }
        switch first.kind {
        case .moveTo(let folder):
            // Roll back moveToFolder's optimistic Inbox removal — the move
            // didn't happen (yet), so put the mail back where the user still
            // sees it; a later retry that lands re-strips `inbox` via the
            // drain's postSyncInboxUntagIDs pass. Background per
            // ARCHITECTURE.md rule 2 — no user gesture: this is the queue
            // worker's failure path (parks before the write gate).
            try? await notmuch.tag(add: ["inbox"], remove: [InboxAdoptionEngine.unboxedTag],
                                   matching: AppState.idSelector(batch.map(\.messageID)),
                                   lane: .background)
            hooks.bumpInboxVersion()
            await parkOrBanner(batch, folder: folder, account: account, error: error)
        case .moveBack(_, let folder):
            await parkOrBanner(batch, folder: folder, account: account, error: error)
        // Labels roll back the L0 OVERLAY instead of a tag — the chip goes
        // away, because the label didn't happen. Same park-or-banner policy:
        // the intents are idempotent, so the retry lane is safe for both.
        case .addToFolder(let folder), .removeFromFolder(let folder):
            membershipOverlay.rollback(batch)
            await parkOrBanner(batch, folder: folder, account: account, error: error)
        case .trash, .restoreFromTrash, .routeSpam, .rescueSpam:
            break
        }
    }

    /// Park a retryable move failure quietly; banner a permanent one (or the
    /// intents a park just exhausted) immediately.
    private func parkOrBanner(_ batch: [MailIntent], folder: String,
                              account: Account, error: Error?) async {
        if let error, !MoveRetryStore.isRetryable(error) {
            moveRetries.clear(batch)   // no point retrying a refusal already parked
            await NestNotifier.postMoveFailed(count: batch.count, folder: folder,
                                              account: account.address)
            return
        }
        let exhausted = moveRetries.park(batch)
        guard !exhausted.isEmpty else { return }
        await NestNotifier.postMoveFailed(count: exhausted.count, folder: folder,
                                          account: account.address)
    }

    /// The folder-move reconcile (AppState's afterSync): re-queue parked moves
    /// whose account's channel just synced OK — the channel's success is the
    /// "server is reachable again" signal — and banner the moves being
    /// abandoned for age (the give-up moment can arrive without another
    /// execution attempt).
    func retryStrandedMoves(syncedOK: Set<String>) async {
        let (retry, gaveUp) = moveRetries.dueForRetry(syncedOK: syncedOK)
        await bannerAbandonedMoves(gaveUp)
        guard !retry.isEmpty else { return }
        DebugLog.log("move reconcile: re-queuing \(retry.count) parked folder move(s)")
        await mailOps.enqueue(retry)
    }

    /// One failure banner per account × folder × verb group. Grouping by the
    /// NOUN too (0.0.74) so an abandoned label never banners "Move failed".
    private func bannerAbandonedMoves(_ intents: [MailIntent]) async {
        var groups: [String: (folder: String, address: String, noun: String, count: Int)] = [:]
        for intent in intents {
            guard let folder = intent.owedFolder else { continue }
            let address = account(forMaildir: intent.accountMaildir)?.address ?? ""
            let key = "\(intent.accountMaildir)|\(folder)|\(intent.failureNoun)"
            groups[key, default: (folder, address, intent.failureNoun, 0)].count += 1
        }
        for group in groups.values {
            await NestNotifier.postMoveFailed(count: group.count, folder: group.folder,
                                              account: group.address, noun: group.noun)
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
            defer { hooks.noteReconcileProgress() }   // one account done, moved or not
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
        let root = "\(MbsyncConfig.maildirRoot)/"
        let purged = await Task.detached(priority: .utility) { () -> [String] in   // off main (#21)
            paths.filter { $0.hasPrefix(root) && (try? FileManager.default.removeItem(atPath: $0)) != nil }
        }.value
        for p in purged {
            DebugLog.log("spam reconcile: purged local orphan (no server copy in its folder): \(p)")
        }
        guard !purged.isEmpty else { return }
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
            defer { hooks.noteReconcileProgress() }   // one account done, moved or not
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

    /// A user's Mark as Spam: filed, the move owed to the server (`spam-routing`),
    /// any suspicion answered, and no rescue owed any more.
    nonisolated static let userSpamTagPlan =
        (add: ["spam", "spam-checked", "spam-routing"],
         remove: ["inbox", "suspected-spam", ReplyRescue.serverSpamTag, SpamPipeline.rescueRoutingTag])

    /// A user's Not Spam: verdict cleared, and the move out of the junk folder
    /// owed to the server (`rescue-routing`). `inbox` is added separately, only
    /// to copies that are not trashed.
    nonisolated static let userNotSpamTagPlan =
        (add: ["spam-checked", SpamPipeline.rescueRoutingTag],
         remove: ["spam", "spam-routing", "suspected-spam", ReplyRescue.serverSpamTag])

    /// Selector for rescued-but-stranded messages — the not-spam mirror of the
    /// stranded-spam query below. Every rescue (Not Spam, its undo twin, the
    /// reply rescue) tags `rescue-routing`, and the post-index pass clears it
    /// once the file is out of the junk folder. So "in a junk folder, marked,
    /// not spam" is a rescue whose move is still owed to the server.
    ///
    /// It must key off the marker, never `spam-checked`: every classified inbox
    /// message is `spam-checked`, so the old "checked and not spam" form also
    /// matched mail another client had just junked and moved it back to INBOX
    /// (field report 2026-11-11).
    /// (`deleted` needs no exclusion: files() honors notmuch's exclude_tags.)
    static func strandedRescueSelector(junkPaths: [String]) -> String? {
        guard !junkPaths.isEmpty else { return nil }
        let clause = junkPaths.map { "folder:\"\($0)\"" }.joined(separator: " or ")
        return "(\(clause)) and tag:\(SpamPipeline.rescueRoutingTag) and not tag:spam"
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
        guard !AppDefaults.store.bool(forKey: Self.suspectedMigrationKey) else { return }
        let candidates = (try? await notmuch.files(matching: stranded, lane: .background)) ?? []
        guard !candidates.isEmpty else {
            AppDefaults.store.set(true, forKey: Self.suspectedMigrationKey)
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
        if allWritesLanded { AppDefaults.store.set(true, forKey: Self.suspectedMigrationKey) }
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

    /// Resolve a label's `MailFolder` from the account maildir + relative path
    /// an undo record carries (it stores paths, not folder objects — a folder
    /// can be renamed between the op and the undo).
    private func userFolder(accountMaildir: String, relativePath: String) -> MailFolder? {
        guard let account = account(forMaildir: accountMaildir) else { return nil }
        return folders.folders(forAccountID: account.id)
            .first { $0.relativePath == relativePath }
    }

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
        var folderChanges: [UndoableOperation.FolderChange] = []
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
        // Labels (0.0.74). The inverse is normally the opposite label intent,
        // carried in `folderChanges` — there is nothing to move BACK. The toast
        // names the leaf, matching the chip the user just saw appear or vanish.
        case let .labeled(label):
            kind = .addToFolder
            destinationName = Self.leaf(label)
            moves = []
            folderChanges = Self.folderChanges(from: locations, folder: label, ids: o.messageIDs)
        case let .unlabeled(label, movedTo):
            kind = .removeFromFolder
            destinationName = Self.leaf(label)
            if let movedTo {
                // The RESCUE case: this was really a move, so the inverse is a
                // move back INTO the label. `moves` being non-empty is also how
                // `applyInverse` and the toast tell the two apart.
                moves = UndoableOperation.moveBacks(
                    locations: locations.filter { o.messageIDs.contains($0.messageID) }
                        .map { .init(accountMaildir: $0.accountMaildir,
                                     sourceFolder: label, messageID: $0.messageID) }
                ) { _ in movedTo }
                folderChanges = []
            } else {
                moves = []
                folderChanges = Self.folderChanges(from: locations, folder: label, ids: o.messageIDs)
            }
        }
        hooks.pushUndo(UndoableOperation(id: UUID(), kind: kind, messageIDs: o.messageIDs,
                                         moves: moves, unreadMessageIDs: o.unreadMessageIDs,
                                         destinationName: destinationName,
                                         groupID: groupID, groupLabel: groupLabel,
                                         folderChanges: folderChanges))
    }

    /// Last path component — what a toast or chip shows.
    nonisolated static func leaf(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    /// Group a label change by account, so the inverse is one intent batch per
    /// account. Pure so the grouping is unit-testable.
    nonisolated static func folderChanges(from locations: [UndoableOperation.Location],
                                         folder: String,
                                         ids: [String]) -> [UndoableOperation.FolderChange] {
        var byAccount: [String: [String]] = [:]
        var order: [String] = []
        let acted = Set(ids)
        for loc in locations where acted.contains(loc.messageID) {
            if byAccount[loc.accountMaildir] == nil { order.append(loc.accountMaildir) }
            if !(byAccount[loc.accountMaildir]?.contains(loc.messageID) ?? false) {
                byAccount[loc.accountMaildir, default: []].append(loc.messageID)
            }
        }
        return order.compactMap { account in
            guard let ids = byAccount[account] else { return nil }
            return UndoableOperation.FolderChange(accountMaildir: account, folder: folder, messageIDs: ids)
        }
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
        // Labels (0.0.74): no tag to restore — the inverse is simply the
        // opposite intent. Enqueued, so an undo BEFORE the drain cancels the
        // pair outright and the server never hears about either.
        case .addToFolder:                                          // undo label → remove it
            for change in op.folderChanges {
                if let folder = userFolder(accountMaildir: change.accountMaildir, relativePath: change.folder) {
                    membershipOverlay.remove(messageIDs: change.messageIDs, folder: folder)
                }
            }
            await mailOps.enqueue(op.folderChanges.flatMap { c in
                c.messageIDs.map { MailIntent(accountMaildir: c.accountMaildir, messageID: $0,
                                              sourceFolder: c.folder,
                                              kind: .removeFromFolder(folder: c.folder)) }
            })
        case .removeFromFolder:                                       // undo removal → put it back
            // The RESCUE case removed the label by MOVING the message out, so
            // its inverse is a move back into the label — not an addToFolder,
            // which would leave a stray copy in the archive.
            if !op.moves.isEmpty {
                await mailOps.enqueue(op.moves.flatMap { m in
                    m.messageIDs.map { MailIntent(accountMaildir: m.accountMaildir, messageID: $0,
                                                  sourceFolder: m.from,
                                                  kind: .moveBack(from: m.from, to: m.to)) }
                })
                break
            }
            for change in op.folderChanges {
                if let folder = userFolder(accountMaildir: change.accountMaildir, relativePath: change.folder) {
                    membershipOverlay.add(messageIDs: change.messageIDs, folder: folder)
                }
            }
            await mailOps.enqueue(op.folderChanges.flatMap { c in
                c.messageIDs.map { MailIntent(accountMaildir: c.accountMaildir, messageID: $0,
                                              sourceFolder: c.folder,
                                              kind: .addToFolder(folder: c.folder)) }
            })
        case .markSpam:                                          // undo mark-spam → not spam
            try? await notmuch.tag(add: ["inbox", "spam-checked", SpamPipeline.rescueRoutingTag],
                                   remove: ["spam", "spam-routing"], matching: sel)
            hooks.bumpInboxVersion()
            // rescueSpam is routeSpam's inverse — cancels a still-pending filing.
            await mailOps.enqueue(op.moves.flatMap { m in
                m.messageIDs.map { MailIntent(accountMaildir: m.accountMaildir, messageID: $0,
                                              sourceFolder: m.from, kind: .rescueSpam) }
            })
            retractRules(op, isSpam: true)
        case .markNotSpam:                                       // undo mark-not-spam → spam
            try? await notmuch.tag(add: ["spam", "spam-checked", "spam-routing"],
                                   remove: ["inbox", SpamPipeline.rescueRoutingTag], matching: sel)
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

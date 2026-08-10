import Foundation
import SwiftUI

/// Folder knowledge, extracted from AppState (decomposition cut #4): the
/// per-account folder cache (scan/order/hidden), the server-side folder verbs
/// (create/rename/empty/delete + subscription reconcile), and every
/// role-derived path helper the other engines used to borrow through hooks —
/// spam/archive resolution, drafts/sent/trash/junk paths, the inbox clause.
///
/// This is the load-bearing store: SyncEngine's afterSync, TriageEngine's
/// routing, and AssistantEngine's exclusions all resolve folders here now,
/// instead of through seven per-engine hooks back into AppState.
///
/// Views observe it directly (`.environmentObject(state.folderStore)`) — a
/// folder scan landing re-renders the sidebar, not every AppState observer.
@MainActor
final class FolderStore: ObservableObject {

    // MARK: - Observed state

    /// Folder cache per account id, custom-ordered. Filled lazily by
    /// `loadFolders`; `folders(forAccountID:)` triggers the scan on a miss.
    @Published private(set) var accountFolders: [String: [MailFolder]] = [:]
    /// Saved drag-order per account id (relative paths, persisted).
    @Published private(set) var folderOrder: [String: [String]] = [:]
    /// Hidden (unsubscribed) folders per account id (persisted).
    @Published private(set) var hiddenFolders: [String: Set<String>] = [:]

    // MARK: - Wiring

    struct Hooks {
        var accounts: @MainActor () -> [Account]
        var mailServer: @MainActor (Account) -> MailServer?
        var smtpAuth: @MainActor (Account, MailServer) async throws -> SMTPClient.Auth
        /// `notmuch new` after an on-disk folder rename/delete.
        var reindex: @MainActor () async -> Void
        var bumpInboxVersion: @MainActor () -> Void
        var refreshMail: @MainActor () -> Void
        var refreshUnreadCounts: @MainActor () -> Void
        /// Escape the sidebar selection when its folder is renamed away (new id)
        /// or deleted (nil → fall back to the inbox).
        var remapSelection: @MainActor (_ fromFolderID: String, _ toFolderID: String?) -> Void
        /// Publish a permanent-delete `MailEvent` (BACKUPS.md §2.3) — the
        /// tombstone writer is just another `mailEvents` subscriber; this
        /// store never touches the sidecar directly.
        var publishPurge: @MainActor (_ messageIDs: [String], _ reason: String) -> Void
    }

    private let notmuch: NotmuchClient
    private let hooks: Hooks

    init(notmuch: NotmuchClient, hooks: Hooks) {
        self.notmuch = notmuch
        self.hooks = hooks
        loadFolderOrder()
        loadHiddenFolders()
    }

    // MARK: - The cache

    /// Account ids with a folder scan in flight — a cold cache can be probed
    /// once per body evaluation, and each miss must not spawn another walk.
    private var folderScansInFlight: Set<String> = []

    /// An account's folders — from cache, else kick a scan (the @Published
    /// cache re-renders whoever asked when it lands).
    func folders(forAccountID id: String) -> [MailFolder] {
        if let cached = accountFolders[id] { return cached }
        if let account = hooks.accounts().first(where: { $0.id == id }) { loadFolders(for: account) }
        return []
    }

    /// Scan an account's maildir for its folders (off the main thread) and cache,
    /// applying any saved custom order. Deduped per account while in flight.
    func loadFolders(for account: Account) {
        guard !folderScansInFlight.contains(account.id) else { return }
        folderScansInFlight.insert(account.id)
        Task.detached(priority: .userInitiated) {
            let folders = FolderScanner.folders(accountMaildir: account.maildir)
            await MainActor.run {
                self.accountFolders[account.id] = self.applyFolderOrder(folders, accountID: account.id)
                self.folderScansInFlight.remove(account.id)
            }
        }
    }

    /// Await-able cache warm — `loadFolders`' exact scan+order path, but the
    /// caller resumes only AFTER the cache holds the result. A test seam
    /// (TESTING.md): production callers stay on the fire-and-forget
    /// `loadFolders` (the 2026-07-08 launch-crash rule — never block on a
    /// folder scan), but a test asserting on role-derived paths must be able
    /// to SEE the warm land deterministically instead of polling for it.
    func warmFolderCache(for account: Account) async {
        let scanned = await Task.detached(priority: .userInitiated) {
            FolderScanner.folders(accountMaildir: account.maildir)
        }.value
        accountFolders[account.id] = applyFolderOrder(scanned, accountID: account.id)
    }

    /// Warm only when the account has no cached folders yet. The vault pass
    /// calls this every sync tick to guarantee role paths exist BEFORE the
    /// condemned snapshot (a cold cache returned empty trash/junk paths, the
    /// snapshot wiped itself, and the first sync of the day — the one
    /// carrying Gmail's overnight 30-day purges — turned every routine purge
    /// into Fallen; 2026-08-10, the 22). A per-tick unconditional scan would
    /// be waste, hence the cold-only guard.
    func warmFolderCacheIfCold(for account: Account) async {
        guard accountFolders[account.id] == nil else { return }
        await warmFolderCache(for: account)
    }

    /// Refresh folders for every account we've already loaded (e.g. after a sync
    /// brings a new folder, or one we created is mirrored back).
    func refreshLoadedFolders() {
        for id in accountFolders.keys {
            if let account = hooks.accounts().first(where: { $0.id == id }) { loadFolders(for: account) }
        }
    }

    /// Re-sort scanned folders by the account's saved custom order (folders not in
    /// the saved order fall back to the default common-first ordering).
    private func applyFolderOrder(_ folders: [MailFolder], accountID: String) -> [MailFolder] {
        guard let order = folderOrder[accountID], !order.isEmpty else { return folders }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return folders.sorted { a, b in
            let ra = rank[a.relativePath] ?? Int.max
            let rb = rank[b.relativePath] ?? Int.max
            return ra != rb ? ra < rb : a.sortKey < b.sortKey
        }
    }

    /// Drag-reorder a folder within an account's list to `toIndex`; persists.
    func moveFolder(accountID: String, folderID: String, toIndex: Int) {
        guard var folders = accountFolders[accountID],
              let from = folders.firstIndex(where: { $0.id == folderID }) else { return }
        let moved = folders.remove(at: from)
        let dest = min(max(from < toIndex ? toIndex - 1 : toIndex, 0), folders.count)
        folders.insert(moved, at: dest)
        accountFolders[accountID] = folders
        folderOrder[accountID] = folders.map { $0.relativePath }
        persistFolderOrder()
    }

    private func persistFolderOrder() {
        if let data = try? JSONEncoder().encode(folderOrder) {
            UserDefaults.standard.set(data, forKey: "folderOrder")
        }
    }

    private func loadFolderOrder() {
        if let data = UserDefaults.standard.data(forKey: "folderOrder"),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            folderOrder = decoded
        }
    }

    // MARK: - Hidden folders ↔ server subscriptions

    func isFolderHidden(accountID: String, relativePath: String) -> Bool {
        hiddenFolders[accountID]?.contains(relativePath) ?? false
    }

    /// `pushToServer: false` is the reconcile path (the change CAME from the
    /// server — pushing it back would be an echo).
    func setFolder(relativePath: String, hidden: Bool, accountID: String, pushToServer: Bool = true) {
        var set = hiddenFolders[accountID] ?? []
        if hidden { set.insert(relativePath) } else { set.remove(relativePath) }
        hiddenFolders[accountID] = set.isEmpty ? nil : set
        if let data = try? JSONEncoder().encode(hiddenFolders.mapValues(Array.init)) {
            UserDefaults.standard.set(data, forKey: "hiddenFolders")
        }
        guard pushToServer else { return }
        // Hide/Show on a CUSTOM folder IS unsubscribe/subscribe now — push it so
        // Postbox and every other client see the same list. Common folders stay
        // local-only (never unsubscribe an Inbox/Sent from the server).
        guard let account = hooks.accounts().first(where: { $0.id == accountID }),
              let folder = folders(forAccountID: accountID).first(where: { $0.relativePath == relativePath }),
              folder.common == nil,
              let server = hooks.mailServer(account) else { return }
        Task {
            guard let auth = try? await hooks.smtpAuth(account, server) else { return }
            do {
                try await IMAPClient(server: server)
                    .setSubscribed(relativePath, !hidden, username: account.username, auth: auth)
            } catch {
                DebugLog.log("subscription push failed (\(relativePath)): \(error.localizedDescription)")
            }
        }
    }

    private func loadHiddenFolders() {
        if let data = UserDefaults.standard.data(forKey: "hiddenFolders"),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            hiddenFolders = decoded.mapValues(Set.init)
        }
    }

    /// After every sync, fold the server's IMAP subscription list (LSUB) into
    /// folder visibility: a CUSTOM folder the account isn't subscribed to hides,
    /// a re-subscribed one reappears — the sidebar auto-matches Postbox and any
    /// other client, continuously. Hide/Show pushes the inverse direction (see
    /// `setFolder`), so the two sides converge instead of fighting. Common
    /// folders are never touched. Best-effort: LSUB failing or returning
    /// nothing leaves the current state alone.
    func reconcileSubscriptions() {
        for account in hooks.accounts() {
            guard let server = hooks.mailServer(account) else { continue }
            Task {
                guard let auth = try? await hooks.smtpAuth(account, server),
                      let subscribed = try? await IMAPClient(server: server)
                          .subscribedMailboxes(username: account.username, auth: auth),
                      !subscribed.isEmpty else { return }
                let subSet = Set(subscribed.map { $0.lowercased() })
                let scanned = folders(forAccountID: account.id)
                guard !scanned.isEmpty else { return }   // folder cache cold → retry on a later sync
                for folder in scanned where folder.common == nil {
                    let shouldHide = !subSet.contains(folder.relativePath.lowercased())
                    if shouldHide != isFolderHidden(accountID: account.id, relativePath: folder.relativePath) {
                        setFolder(relativePath: folder.relativePath, hidden: shouldHide,
                                  accountID: account.id, pushToServer: false)
                    }
                }
            }
        }
    }

    // MARK: - Server-side folder verbs

    /// Create a folder under an account's maildir. It shows immediately (local
    /// maildir) and is created + SUBSCRIBED server-side right away, so the
    /// post-sync `reconcileSubscriptions` — which hides any custom folder missing
    /// from the server's LSUB — doesn't flicker it hidden until a later sync.
    /// (mbsync's `Create Both` would mirror the maildir up eventually, but without
    /// subscribing it, which is exactly what left a fresh folder hidden.)
    func createFolder(in account: Account, named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.contains("/") else { return }
        let base = "\(MbsyncConfig.maildirRoot)/\(account.maildir)/\(trimmed)"
        let fm = FileManager.default
        for sub in ["cur", "new", "tmp"] {
            try? fm.createDirectory(atPath: "\(base)/\(sub)", withIntermediateDirectories: true)
        }
        loadFolders(for: account)
        guard let server = hooks.mailServer(account) else { return }
        Task {   // async + best-effort; the local folder already shows
            guard let auth = try? await hooks.smtpAuth(account, server) else { return }
            do {
                try await IMAPClient(server: server)
                    .createMailbox(trimmed, username: account.username, auth: auth)
            } catch {
                DebugLog.log("createFolder: server-side create/subscribe failed (\(trimmed)): \(error.localizedDescription)")
            }
        }
    }

    /// PHYSICAL message count for a folder — for destructive-action confirms.
    /// Must count what "Empty Folder" will actually delete: a Spam/Trash
    /// folder's contents are tagged `spam`/`deleted`, and a plain folder count
    /// excludes those — it said "0 messages" over a Spam folder holding
    /// thousands, then emptied them all (2026-07-14).
    func folderMessageCount(_ folder: MailFolder) async -> Int {
        (try? await notmuch.count(.folderContents(folder.notmuchPath), lane: .background)) ?? 0
    }

    /// Clear `unread` across every message in a folder.
    func markFolderRead(_ folder: MailFolder) {
        Task {
            try? await notmuch.tag(remove: ["unread"], matching: "folder:\"\(folder.notmuchPath)\"")
            hooks.bumpInboxVersion()
            hooks.refreshUnreadCounts()
        }
    }

    /// Resolve a folder's account + auth for a server-side folder operation.
    private func folderTarget(_ folder: MailFolder) async -> (Account, MailServer, SMTPClient.Auth)? {
        guard let account = hooks.accounts().first(where: { $0.maildir == folder.accountMaildir }),
              let server = hooks.mailServer(account),
              let auth = try? await hooks.smtpAuth(account, server) else { return nil }
        return (account, server, auth)
    }

    /// Rename a (custom) folder server-side AND on disk in lockstep — a one-sided
    /// rename would be undone by mbsync's `Create Both`. The new leaf keeps the
    /// folder's parent path. Reindexes so `folder:` queries pick up the new path.
    func renameFolder(_ folder: MailFolder, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.contains("/"), folder.common == nil else { return }
        let parent: String
        if let slash = folder.relativePath.lastIndex(of: "/") {
            parent = String(folder.relativePath[..<slash]) + "/"
        } else {
            parent = ""
        }
        let newRel = parent + trimmed
        guard newRel != folder.relativePath else { return }
        Task {
            guard let (account, server, auth) = await folderTarget(folder) else { return }
            do {
                try await IMAPClient(server: server)
                    .renameMailbox(folder.relativePath, to: newRel, username: account.username, auth: auth)
                let root = "\(MbsyncConfig.maildirRoot)/\(folder.accountMaildir)"
                do {
                    try FileManager.default.moveItem(atPath: "\(root)/\(folder.relativePath)",
                                                     toPath: "\(root)/\(newRel)")
                } catch {
                    DebugLog.log("rename folder: local move failed (mbsync may recreate the old name): \(error)")
                }
                await hooks.reindex()
                let renamed = MailFolder.classify(accountMaildir: folder.accountMaildir, relativePath: newRel)
                hooks.remapSelection(folder.id, renamed.id)
                loadFolders(for: account)
                hooks.bumpInboxVersion()
            } catch {
                DebugLog.log("rename folder failed (\(folder.notmuchPath)): \(error.localizedDescription)")
            }
        }
    }

    /// A folder-scoped selector that lifts notmuch's default deleted/spam
    /// exclusion (the `unexcludedSelector` trick) — Empty Folder/Delete Folder
    /// must be able to name EVERY id physically in the folder, including when
    /// the folder itself IS Trash or Spam. Pure so it's unit-testable without
    /// any I/O.
    nonisolated static func unexcludedFolderSelector(_ folder: MailFolder) -> String {
        "path:\(folder.notmuchPath)/** and (tag:deleted or not tag:deleted) and (tag:spam or not tag:spam)"
    }

    /// Empty a folder: expunge every message server-side, then sync so mbsync's
    /// `Gone` propagation removes the local copies (same model as trashing mail).
    func emptyFolder(_ folder: MailFolder) {
        Task {
            guard let (account, server, auth) = await folderTarget(folder) else { return }
            // Tombstone BEFORE the server expunge (BACKUPS.md §2.3): the actual
            // byte-removal is deferred to the NEXT mbsync's `Expunge Near`, so
            // the Fallen reconcile must already know this was intentional
            // by the time that fires — resolve every id in the folder now,
            // while the files still exist to be queried.
            let ids = (try? await notmuch.messageIDs(
                matching: Self.unexcludedFolderSelector(folder), lane: .background)) ?? []
            if !ids.isEmpty {
                hooks.publishPurge(ids, "emptied folder “\(folder.display)”")
            }
            do {
                try await IMAPClient(server: server)
                    .emptyMailbox(folder.relativePath, username: account.username, auth: auth)
                hooks.refreshMail()   // pull the expunges into the local index
            } catch {
                DebugLog.log("empty folder failed (\(folder.notmuchPath)): \(error.localizedDescription)")
            }
        }
    }

    /// Delete a (custom) folder server-side AND on disk in lockstep — removing
    /// only the server copy would let mbsync's `Create Both` resurrect an empty
    /// folder. Jumps the selection away if the deleted folder was selected.
    func deleteFolder(_ folder: MailFolder) {
        guard folder.common == nil else { return }   // never delete system folders
        Task {
            guard let (account, server, auth) = await folderTarget(folder) else { return }
            // Same tombstone-before-delete discipline as emptyFolder (BACKUPS.md
            // §2.3) — the local `removeItem` below is itself the byte-removal
            // here (no mbsync round-trip needed), so resolve ids BEFORE it.
            let ids = (try? await notmuch.messageIDs(
                matching: Self.unexcludedFolderSelector(folder), lane: .background)) ?? []
            if !ids.isEmpty {
                hooks.publishPurge(ids, "deleted folder “\(folder.display)”")
            }
            do {
                try await IMAPClient(server: server)
                    .deleteMailbox(folder.relativePath, username: account.username, auth: auth)
                let path = "\(MbsyncConfig.maildirRoot)/\(folder.accountMaildir)/\(folder.relativePath)"
                do {
                    try FileManager.default.removeItem(atPath: path)
                } catch {
                    DebugLog.log("delete folder: local remove failed (mbsync may recreate it): \(error)")
                }
                await hooks.reindex()
                hooks.remapSelection(folder.id, nil)
                loadFolders(for: account)
                hooks.bumpInboxVersion()
            } catch {
                DebugLog.log("delete folder failed (\(folder.notmuchPath)): \(error.localizedDescription)")
            }
        }
    }

    /// The common folders present across a group's member accounts, in order.
    func commonFolders(inGroup group: MailGroup) -> [CommonFolder] {
        var present: Set<CommonFolder> = []
        for address in group.accounts {
            for folder in folders(forAccountID: address) {
                if let common = folder.common { present.insert(common) }
            }
        }
        return CommonFolder.allCases.filter { present.contains($0) }
    }

    // MARK: - Role-derived paths (what the other engines resolve here)

    /// The account's Spam folder name (the one the server learns from).
    func spamFolderName(for account: Account) -> String? {
        Self.preferredSpamFolder(from: folders(forAccountID: account.id))
    }

    /// Pick the Spam destination from an account's scanned folders. The junk-ROLE
    /// folder wins, and within the role the provider container ("[Gmail]/Spam")
    /// beats a bare same-named label: moving into a top-level "Spam" label does
    /// NOT land in Gmail's Spam — the filing then never shows in Vireo's Spam
    /// view (which reads the junk-role folders) OR in Gmail's own Spam. A folder
    /// literally named "Spam" is only the fallback when no junk role resolved.
    nonisolated static func preferredSpamFolder(from scanned: [MailFolder]) -> String {
        let junk = scanned.filter { $0.common == .junk }
        if let provider = junk.first(where: {
            $0.relativePath.hasPrefix("[Gmail]/") || $0.relativePath.hasPrefix("[Google Mail]/")
        }) {
            return provider.relativePath
        }
        if let role = junk.first { return role.relativePath }
        if let exact = scanned.first(where: { $0.relativePath.caseInsensitiveCompare("Spam") == .orderedSame }) {
            return exact.relativePath
        }
        return "Spam"
    }

    /// The account's Archive folder, if it has a real one (a literal "Archive"
    /// folder or an explicit override) — NOT a Gmail-style "All Mail", where
    /// archiving is just dropping the inbox label. nil → archive stays tag-only.
    func archiveMailFolder(for account: Account) -> MailFolder? {
        let scanned = folders(forAccountID: account.id)
        if let override = account.folder(for: .archive), !override.isEmpty,
           let f = scanned.first(where: { $0.relativePath.caseInsensitiveCompare(override) == .orderedSame }) {
            return f
        }
        return scanned.first(where: { $0.relativePath.caseInsensitiveCompare("Archive") == .orderedSame })
    }

    /// notmuch `folder:` clauses for every account's INBOX, OR-joined.
    func inboxFolderClause() -> String {
        hooks.accounts().map { "folder:\"\($0.maildir)/INBOX\"" }.joined(separator: " or ")
    }

    /// notmuch paths of every account's folders holding `role`.
    private func rolePaths(_ role: CommonFolder) -> [String] {
        hooks.accounts().flatMap { account in
            folders(forAccountID: account.id)
                .filter { $0.common == role }
                .map(\.notmuchPath)
        }
    }

    /// notmuch paths of every account's drafts-role folders (Drafts, [Gmail]/Drafts, …).
    func draftsFolderPaths() -> [String] { rolePaths(.drafts) }

    /// notmuch paths of every account's sent-role folders ("Sent", "[Gmail]/Sent Mail", …).
    func sentFolderPaths() -> [String] { rolePaths(.sent) }

    /// notmuch paths of every account's trash-role folders (Trash, [Gmail]/Trash, …).
    func trashFolderPaths() -> [String] { rolePaths(.trash) }

    /// notmuch paths of every account's spam/junk-role folders (Spam, Junk, …).
    func junkFolderPaths() -> [String] { rolePaths(.junk) }

    /// notmuch clause matching every account's sent-role folder. Empty when no
    /// account has synced one yet.
    func sentFolderClause() -> String {
        sentFolderPaths().map { "folder:\"\($0)\"" }.joined(separator: " or ")
    }
}

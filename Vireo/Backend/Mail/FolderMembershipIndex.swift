import Foundation
import SwiftUI

/// Which labels each THREAD carries, so the message list can show Gmail-style
/// label pills beside a subject (0.0.74).
///
/// The list can't answer this from a row: `ThreadSummary` comes from
/// `notmuch search --output=summary`, which carries tags but no filenames, and
/// resolving files per row would put a notmuch subprocess on the list-reload
/// hot path — the exact thing the lane rules exist to prevent.
///
/// So the question is inverted. Instead of asking each row "which labels?",
/// this asks each LABEL "which threads?" — one
/// `search --output=threads folder:"…"` per custom folder, on the background
/// lane, cached. That is a handful of the cheapest query notmuch has (17
/// folders across 18 accounts on the maintainer's machine), refreshed when the
/// index changes rather than when the list renders, so a reload costs a
/// dictionary lookup.
///
/// **Why not a `label/…` tag?** It would ride along in the summary JSON for
/// free, and there is precedent (`kind/*` Flocks, the `event` tag). But it
/// would be a second source of truth for something `folder:` already answers,
/// needing a retag pass per sync, a rewrite on every label rename, and it would
/// pollute `allTags()` — which feeds search autocomplete. A cache can be wrong
/// for a few seconds; a stale tag is wrong until something repairs it.
@MainActor
final class FolderMembershipIndex: ObservableObject {

    /// threadID → the label paths its mail sits in (account-qualified
    /// relativePaths, so two accounts' "Receipts" never merge).
    @Published private(set) var byThread: [String: Set<String>] = [:]

    /// threadID → the account(s) its mail lives in.
    ///
    /// A Set, not one value: a thread genuinely CAN span accounts (mail between
    /// two of the user's own addresses), and pretending otherwise would offer
    /// the wrong mailbox's labels. Usually a single element.
    ///
    /// This is what lets the Label menu name one account in a unified view,
    /// where the sidebar selection says nothing about where a given row lives.
    @Published private(set) var accountsByThread: [String: Set<String>] = [:]

    private let notmuch: NotmuchClient
    private let folders: () -> [MailFolder]
    /// Warms the per-account folder caches before the index reads them. At
    /// launch the caches are COLD (they fill asynchronously off the main
    /// thread — the 2026-07-08 launch-crash rule is never to scan from a view
    /// body), so a refresh that just read them would find no labels, index
    /// nothing, and never retry.
    private let warmFolders: () async -> Void
    /// Every configured account's maildir — the account map covers all of them,
    /// not only the ones that happen to have labels.
    private let allAccountMaildirs: () -> [String]
    private var refreshing = false
    /// Set when a refresh is asked for while one is already running — the
    /// second request is coalesced into one follow-up pass instead of queueing
    /// a subprocess storm behind a burst of label ops.
    private var refreshAgain = false

    init(notmuch: NotmuchClient, folders: @escaping () -> [MailFolder],
         warmFolders: @escaping () async -> Void,
         allAccountMaildirs: @escaping () -> [String]) {
        self.notmuch = notmuch
        self.folders = folders
        self.warmFolders = warmFolders
        self.allAccountMaildirs = allAccountMaildirs
    }

    /// The account(s) a thread's mail lives in — empty when the index hasn't
    /// caught up with it yet.
    func accounts(forThreadID id: String) -> [String] {
        Array(accountsByThread[id] ?? []).sorted()
    }

    /// The labels to show for a row: the indexed truth, with the pending
    /// overlay applied so a just-applied label appears on the next frame
    /// rather than after the next sync.
    func labels(forThreadID id: String, messageID: String,
                overlay: FolderMembershipOverlay, all: [MailFolder]) -> [MailFolder] {
        var paths = byThread[id] ?? []
        paths.formUnion(overlay.adds(for: messageID))
        paths.subtract(overlay.removes(for: messageID))
        guard !paths.isEmpty else { return [] }
        return all.filter { $0.isUserFolder && paths.contains($0.notmuchPath) }
    }

    /// Rebuild the map. Background lane, coalesced, best-effort — a failed
    /// folder simply contributes nothing rather than failing the pass.
    func refresh() {
        guard !refreshing else { refreshAgain = true; return }
        refreshing = true
        Task {
            defer {
                refreshing = false
                if refreshAgain { refreshAgain = false; refresh() }
            }
            await warmFolders()
            let labels = folders().filter(\.isUserFolder)
            guard !labels.isEmpty else { byThread = [:]; accountsByThread = [:]; return }
            var built: [String: Set<String>] = [:]
            for label in labels {
                let ids = (try? await notmuch.threadIDs(matching: "folder:\"\(label.notmuchPath)\"")) ?? []
                for id in ids { built[id, default: []].insert(label.notmuchPath) }
            }
            byThread = built

            // …and which account each thread belongs to, one query per account.
            // The Label menu needs this in a unified view: the sidebar names no
            // account there, and a ThreadSummary carries no account of its own.
            var accounts: [String: Set<String>] = [:]
            for maildir in Set(labels.map(\.accountMaildir)).union(allAccountMaildirs()) {
                let ids = (try? await notmuch.threadIDs(matching: "path:\(maildir)/**")) ?? []
                for id in ids { accounts[id, default: []].insert(maildir) }
            }
            accountsByThread = accounts
            DebugLog.log("folders: indexed \(labels.count) folder(s) over \(built.count) thread(s); "
                         + "\(accounts.count) thread(s) mapped to accounts")
        }
    }
}

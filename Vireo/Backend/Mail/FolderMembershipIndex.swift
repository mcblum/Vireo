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

    private let notmuch: any NotmuchIndexing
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

    init(notmuch: any NotmuchIndexing, folders: @escaping () -> [MailFolder],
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

    /// Bumped by every `refresh()` pass. A pass publishes only if it is still
    /// the newest one when its fold comes back, so a slow, stale fold can never
    /// overwrite the result of a later pass. Today the coalescing above already
    /// serializes passes; the counter keeps that true if it ever stops being so.
    private var generation = 0

    /// Rebuild the map. Background lane, coalesced, best-effort — a failed
    /// folder simply contributes nothing rather than failing the pass.
    ///
    /// GitLab #19: the queries AND the fold of ~88k thread ids into the two
    /// dictionaries (plus the equality check against what is published) run in
    /// a detached task over value-typed inputs. The main actor only reads the
    /// folder list going in and assigns the finished maps coming out.
    func refresh() {
        guard !refreshing else { refreshAgain = true; return }
        refreshing = true
        generation &+= 1
        let pass = generation
        Task {
            defer {
                refreshing = false
                if refreshAgain { refreshAgain = false; refresh() }
            }
            await rebuildIndex(pass: pass)
        }
    }

    /// One full pass — `refresh()`'s body without the coalescing, awaitable
    /// for tests and the perf suite. Production callers use `refresh()`.
    func rebuildIndex() async {
        generation &+= 1
        await rebuildIndex(pass: generation)
    }

    /// GitLab #19: the queries AND the fold of ~88k thread ids into the two
    /// dictionaries (plus the equality check against what is published) run in
    /// a detached task over value-typed inputs. The main actor only reads the
    /// folder list going in and assigns the finished maps coming out — and only
    /// if `pass` is still the newest generation.
    private func rebuildIndex(pass: Int) async {
        let signpost = Signposts.begin("folders index")
        defer { Signposts.end(signpost) }
        await warmFolders()
        let labels = folders().filter(\.isUserFolder)
        guard !labels.isEmpty else {
            guard pass == generation else { return }
            if !byThread.isEmpty { byThread = [:] }
            if !accountsByThread.isEmpty { accountsByThread = [:] }
            return
        }
        let request = ScanRequest(
            labelPaths: labels.map(\.notmuchPath),
            accountMaildirs: Array(Set(labels.map(\.accountMaildir)).union(allAccountMaildirs())).sorted(),
            published: Snapshot(byThread: byThread, accountsByThread: accountsByThread))
        let notmuch = self.notmuch
        let result = await Task.detached(priority: .utility) {
            await Self.scan(request, notmuch: notmuch)
        }.value
        guard pass == generation else { return }
        // The only main-actor work: two assignments, each skipped when the
        // detached task found the map unchanged.
        if let changed = result.byThread { byThread = changed }
        if let changed = result.accountsByThread { accountsByThread = changed }
        DebugLog.log("folders: indexed \(labels.count) folder(s) over \(result.threadCount) thread(s); "
                     + "\(result.accountThreadCount) thread(s) mapped to accounts")
    }

    // MARK: - Off-main scan + fold (pure, nonisolated)

    /// The two published maps, as one value for the equality check.
    struct Snapshot: Equatable, Sendable {
        var byThread: [String: Set<String>]
        var accountsByThread: [String: Set<String>]
    }

    /// Everything the scan needs, captured on the main actor as plain values.
    struct ScanRequest: Sendable {
        let labelPaths: [String]
        let accountMaildirs: [String]
        /// What is published right now — the scan returns nil for a map that
        /// came out identical, so an unchanged pass publishes nothing.
        let published: Snapshot
    }

    /// The scan's answer: nil means "unchanged, don't publish".
    struct ScanResult: Sendable {
        let byThread: [String: Set<String>]?
        let accountsByThread: [String: Set<String>]?
        let threadCount: Int
        let accountThreadCount: Int
    }

    /// One query result: the key every id in `ids` is filed under (a label
    /// path or an account maildir).
    struct Group: Sendable, Equatable {
        let key: String
        let ids: [String]
    }

    /// Runs the background-lane queries and the fold. Never on the main actor:
    /// `rebuildIndex` calls it from a detached task.
    nonisolated static func scan(_ request: ScanRequest, notmuch: any NotmuchIndexing) async -> ScanResult {
        var labelGroups: [Group] = []
        for path in request.labelPaths {
            let ids = (try? await notmuch.threadIDs(matching: "folder:\"\(path)\"", lane: .background)) ?? []
            labelGroups.append(Group(key: path, ids: ids))
        }
        // …and which account each thread belongs to, one query per account.
        // The Label menu needs this in a unified view: the sidebar names no
        // account there, and a ThreadSummary carries no account of its own.
        var accountGroups: [Group] = []
        for maildir in request.accountMaildirs {
            let ids = (try? await notmuch.threadIDs(matching: "path:\(maildir)/**", lane: .background)) ?? []
            accountGroups.append(Group(key: maildir, ids: ids))
        }
        return foldResult(labels: labelGroups, accounts: accountGroups, published: request.published)
    }

    /// Folds both query sets and diffs them against what is published. Pure.
    nonisolated static func foldResult(labels: [Group], accounts: [Group], published: Snapshot) -> ScanResult {
        let byThread = fold(labels)
        let accountsByThread = fold(accounts)
        return ScanResult(
            byThread: byThread == published.byThread ? nil : byThread,
            accountsByThread: accountsByThread == published.accountsByThread ? nil : accountsByThread,
            threadCount: byThread.count,
            accountThreadCount: accountsByThread.count)
    }

    /// id → every key whose group listed it. Pure: the 88k-id hot loop (#19).
    nonisolated static func fold(_ groups: [Group]) -> [String: Set<String>] {
        var built: [String: Set<String>] = [:]
        built.reserveCapacity(groups.reduce(0) { $0 + $1.ids.count })
        for group in groups {
            for id in group.ids { built[id, default: []].insert(group.key) }
        }
        return built
    }
}

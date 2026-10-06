import Foundation
import SwiftUI

/// The sidebar's unread/snoozed badge counts, extracted from AppState
/// (decomposition cut #9). Recomputed (debounced) after each sync/triage —
/// which previously meant every recount pass invalidated EVERY AppState
/// observer several times; now only the sidebar re-renders.
@MainActor
final class UnreadCounter: ObservableObject {

    /// Unread-inbox counts shown as sidebar pills. Groups keyed by name (real
    /// groups + "All Accounts"); individual accounts keyed by `account.id`.
    @Published private(set) var groupUnread: [String: Int] = [:]
    @Published private(set) var accountUnread: [String: Int] = [:]
    @Published private(set) var savedSearchUnread: [String: Int] = [:]   // nest name → unread
    @Published private(set) var kindUnread: [String: Int] = [:]          // Flock kind slug → unread
    /// Snoozed THREAD total (not unread — snoozed mail is usually read):
    /// shows the conditional sidebar row + its badge.
    @Published private(set) var snoozedCount = 0
    /// Fallen THREAD total (BACKUPS.md §2.2 — presence, not read state,
    /// same rationale as `snoozedCount`): shows the conditional Fallen
    /// sidebar row + its badge.
    @Published private(set) var fallenCount = 0

    /// One recount pass's inputs, snapshotted by the hook at schedule time.
    struct Scope {
        var groups: [MailGroup]
        var accounts: [Account]
        var nests: [SavedSearch]
        var countKinds = false   // Flocks only count when the assistant is configured
    }

    struct Hooks {
        var scope: @MainActor () -> Scope
        /// The all-mail scope clause for nest and Flock counts — live maildirs
        /// minus Trash/Spam/Sent (query knowledge stays with the query layer;
        /// see `QueryBuilder.allMailScopeClause`). Badges MUST narrow with the
        /// same clause the list narrows rows with, or the pill lies about the
        /// pane it opens.
        var allMailScope: @MainActor (_ unlessQuery: String) -> String?
    }

    private let notmuch: any NotmuchIndexing
    private let folders: FolderStore
    private let hooks: Hooks
    private var recountTask: Task<Void, Never>?

    init(notmuch: any NotmuchIndexing, folders: FolderStore, hooks: Hooks) {
        self.notmuch = notmuch
        self.folders = folders
        self.hooks = hooks
    }

    /// Debounced: rapid `inboxVersion` bumps (e.g. clicking through mail) would
    /// otherwise fire ~N notmuch counts each time and starve the read-tag op on the
    /// serialized notmuch actor. Coalesce to one pass once activity settles.
    func refresh() {
        recountTask?.cancel()
        let scope = hooks.scope()
        recountTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await recount(scope)
        }
    }

    /// One recount pass — the debounced body of `refresh()`, awaitable for
    /// tests and the perf suite. Every count is a background-lane call (no
    /// user gesture), and every publish is equality-guarded. Cancellation-
    /// aware: a newer `refresh()` cancelling the enclosing task stops it
    /// between counts.
    func recount(_ scope: Scope) async {
        var groupOut: [String: Int] = [:]
        for group in scope.groups {
            if Task.isCancelled { return }
            groupOut[group.name] = await unreadInboxCount(forAccounts: group.accounts)
        }
        guard !Task.isCancelled else { return }
        if groupUnread != groupOut { groupUnread = groupOut }
        var acctOut: [String: Int] = [:]
        for account in scope.accounts {
            if Task.isCancelled { return }
            acctOut[account.id] = await unreadInboxCount(forAccounts: [account.id])
        }
        guard !Task.isCancelled else { return }
        if accountUnread != acctOut { accountUnread = acctOut }
        // Nests (saved searches) badge like any mailbox — counted against the
        // stored compiled snapshot, consistent with Mark All as Read.
        var nestOut: [String: Int] = [:]
        for nest in scope.nests {
            if Task.isCancelled { return }
            let scopeClause = nest.inboxOnly
                ? " and tag:inbox"
                : (hooks.allMailScope(nest.query).map { " and \($0)" } ?? "")
            let query = NotmuchQuery.freeText("(\(nest.query))\(scopeClause) and tag:unread")
            nestOut[nest.name] = await threadCount(query)
        }
        guard !Task.isCancelled else { return }
        if savedSearchUnread != nestOut { savedSearchUnread = nestOut }
        // Flocks badge like all-mail nests — unread per kind, scoped to live
        // maildirs with Trash/Spam/Sent excluded. The live half is load-bearing
        // here: a `kind/*` tag outlives the message's files, so counting the tag
        // alone badges Vault ghosts (BACKUPS.md §2.1) over an empty inbox.
        // Skipped entirely when the assistant is off (no kind tags exist).
        var kindOut: [String: Int] = [:]
        if scope.countKinds {
            for kind in MailKind.flocks {
                if Task.isCancelled { return }
                let base = "tag:\(kind.tag)"
                let scopeClause = hooks.allMailScope(base).map { " and \($0)" } ?? ""
                kindOut[kind.rawValue] = await threadCount(.freeText("\(base)\(scopeClause) and tag:unread"))
            }
        }
        guard !Task.isCancelled else { return }
        if kindUnread != kindOut { kindUnread = kindOut }
        let snoozed = await threadCount(.tag("snoozed"))
        guard !Task.isCancelled else { return }
        if snoozedCount != snoozed { snoozedCount = snoozed }
        let fallen = await threadCount(.tag(FallenEngine.fallenTag))
        guard !Task.isCancelled else { return }
        if fallenCount != fallen { fallenCount = fallen }
    }

    /// Unread count across the given accounts' INBOX folders. Returns 0 when none of
    /// them have an inbox folder yet (e.g. a not-yet-synced Gmail account) — unlike the
    /// selection query, it must NOT fall back to the global `tag:inbox`, which would
    /// report every account's unread for an empty one.
    private func unreadInboxCount(forAccounts ids: [String]) async -> Int {
        let parts = ids.flatMap { id in
            folders.folders(forAccountID: id)
                .filter { $0.common == .inbox }
                .map { NotmuchQuery.folder($0.notmuchPath) }
        }
        guard !parts.isEmpty else { return 0 }
        return await threadCount(NotmuchQuery.anyOf(parts).and(.tag("unread")))
    }

    /// One badge's THREAD count. Background lane: badges recount on a timer
    /// and after syncs/triage, never on a gesture's critical path. Failure
    /// reads as 0 (a missing pill, not an error state).
    private func threadCount(_ query: NotmuchQuery) async -> Int {
        (try? await notmuch.count(query, output: .threads, includeSnoozed: false, lane: .background)) ?? 0
    }
}

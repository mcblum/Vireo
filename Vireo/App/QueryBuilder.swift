import Foundation

/// Notmuch query mapping, extracted from AppState (decomposition cut #12a):
/// sidebar route → query, the effective-query assembly (search narrowing,
/// quick filters, the all-mail scope clause), the spam/trash context
/// tests, and the pure selector-clause builders the triage verbs feed on.
///
/// A short-lived VALUE, rebuilt per read from explicit snapshots of store
/// state — it never holds AppState (`AppState.queryBuilder` is the one
/// construction site; the store's members are thin forwarders). The folder
/// inputs stay lazy closures because FolderStore's cache kicks a scan on a
/// miss: the builder must probe exactly when the pre-cut AppState code did,
/// no earlier.
@MainActor
struct QueryBuilder {

    // MARK: - Inputs

    let accounts: [Account]
    let savedSearches: [SavedSearch]
    /// Nest groups (visual grouping; a `.nestGroup` selection unions the
    /// members' stored compiled queries at resolve time — never stored).
    let nestGroups: [NestGroup]
    let sidebarSelection: SidebarRoute?
    /// The saved search whose definition currently occupies the search bar (uuid-keyed).
    let activeSavedSearch: UUID?
    /// The search narrowing as the QUERY layer sees it — compiled chips +
    /// debounced text (`AppState.queryLayerSearchString`).
    let searchTerms: String
    /// Quick-filter query terms (Unread/Flagged/Attachments; Multiple-message
    /// threads is client-side).
    let listFilterTerms: [String]
    /// Messages with a pending "Remind Me" — the Reminders smart mailbox.
    let reminderMessageIDs: Set<String>
    /// Group resolution, including the synthetic "All Accounts" pseudo-group.
    let resolveGroup: @MainActor (String) -> MailGroup?
    /// FolderStore lookups (lazy — see the type comment).
    let folders: @MainActor (String) -> [MailFolder]
    let junkPaths: @MainActor () -> [String]
    let trashPaths: @MainActor () -> [String]
    let sentPaths: @MainActor () -> [String]

    // MARK: - Sidebar selection → query

    /// Query a group's common folder by unioning each member's matching folder.
    private func query(forGroup group: MailGroup, common: CommonFolder) -> NotmuchQuery {
        // Junk/Trash views show their PHYSICAL contents — same exclusion lift as
        // the per-account folder rows in query(for:), or the group's
        // Junk/Trash item shows an empty pane over full folders.
        let liftExclusions = common == .junk || common == .trash
        let parts = group.accounts.flatMap { address in
            folders(address)
                .filter { $0.common == common }
                .map { liftExclusions ? NotmuchQuery.folderContents($0.notmuchPath)
                                      : NotmuchQuery.folder($0.notmuchPath) }
        }
        return parts.isEmpty ? .inbox : .anyOf(parts)
    }

    /// Map the current sidebar selection to a notmuch query.
    var selectedQuery: NotmuchQuery {
        // While a saved search's definition occupies the bar, the bar IS the
        // query — the scope must be all-mail, or edited chips would AND against
        // the stale stored snapshot. Action paths (badges, Mark All as Read) use
        // query(for:) directly and keep the stored snapshot.
        if let active = activeSavedSearch,
           let saved = savedSearches.first(where: { $0.uuid == active }),
           sidebarSelection == saved.route {
            // A nest's terms live in the search bar; the scope is all mail —
            // unless the nest is marked Inbox Only, which narrows the scope.
            return saved.inboxOnly ? .tag("inbox") : .freeText("*")
        }
        return query(for: sidebarSelection)
    }

    /// Map any sidebar route to its notmuch query (so actions can target a
    /// right-clicked row, not just the active selection). nil, an unknown id
    /// (the `.account` catch-all) and any route whose target is gone fall back
    /// to the inbox — the deleted-folder/nest rule.
    func query(for route: SidebarRoute?) -> NotmuchQuery {
        guard let route else { return .inbox }
        switch route {
        case .folder(let path):          return folderQuery(path)
        case .vfolder(let path):         return .path(path)
        case .saved:                     return savedQuery(route)
        case .kind(let kind):            return .tag(kind.tag)
        case .nestGroup(let name):       return nestGroupQuery(name)
        case .groupFolder(let common, let name):
            return resolveGroup(name).map { query(forGroup: $0, common: common) } ?? .inbox
        case .group(let name):           return groupQuery(name)
        case .account(let id):           return accountQuery(id)
        default:                         return builtInQuery(route)
        }
    }

    /// A specific account folder, `.folder(path: <maildir>/<relpath>)`. Junk/Trash
    /// folder views show their PHYSICAL contents — their mail carries the
    /// very tags (`spam`/`deleted`) the standard exclusions strip, which is
    /// why clicking Spam used to show an empty pane over thousands of
    /// messages (2026-07-14). folderContents names both tags to lift that.
    ///
    /// (A SYNTHETIC container — `.vfolder`, 0.0.74 — is an IMAP `\Noselect`
    /// parent that holds subfolders but no maildir of its own, so there is
    /// nothing for `folder:` to match. `path:…/**` is recursive — "everything
    /// filed under Work" — which is the only honest reading of a row that has
    /// no mail of its own. A REAL parent deliberately stays non-recursive
    /// here: clicking "Work" in Gmail shows mail labelled Work, not
    /// Work/Clients.)
    private func folderQuery(_ path: String) -> NotmuchQuery {
        if junkPaths().contains(path) || trashPaths().contains(path) {
            return .folderContents(path)
        }
        return .folder(path)
    }

    /// A saved search: its stored query IS the mailbox (narrowed to the
    /// inbox when the nest is marked Inbox Only — badges and Mark All as
    /// Read must agree with what the list shows). A nest that no longer
    /// exists falls back to the inbox.
    private func savedQuery(_ route: SidebarRoute) -> NotmuchQuery {
        guard let saved = savedSearches.first(where: { $0.route == route }) else { return .inbox }
        let base = NotmuchQuery.freeText(saved.query)
        return saved.inboxOnly ? base.and(.tag("inbox")) : base
    }

    /// A Nest group: the members' stored compiled queries, unioned at
    /// resolve time (each arm keeps its own Inbox Only narrowing, so the
    /// union agrees with the members' badges and Mark All as Read). An
    /// EXISTING but member-less group resolves to a never-matching id term
    /// (the Reminders empty-list idiom) — an empty list is the truthful
    /// view of an empty group; the inbox fallback stays reserved for a
    /// STALE id (group deleted on another launch).
    private func nestGroupQuery(_ name: String) -> NotmuchQuery {
        guard nestGroups.contains(where: { $0.name == name }) else { return .inbox }
        let members = savedSearches.filter { $0.group == name }
        guard !members.isEmpty else { return .freeText("id:vireo-empty-nest-group") }
        return .anyOf(members.map { member in
            let base = NotmuchQuery.freeText(member.query)
            return member.inboxOnly ? base.and(.tag("inbox")) : base
        })
    }

    /// An account group's all-mail view: its members' maildirs.
    private func groupQuery(_ name: String) -> NotmuchQuery {
        guard let group = resolveGroup(name) else { return .inbox }
        let paths = group.accounts
            .compactMap { addr in accounts.first(where: { $0.id == addr })?.maildir }
            .map { NotmuchQuery.path($0) }
        return paths.isEmpty ? .inbox : .anyOf(paths)
    }

    /// A bare account id → all of that account's mail; an unknown id → inbox.
    private func accountQuery(_ id: String) -> NotmuchQuery {
        guard let acct = accounts.first(where: { $0.id == id }) else { return .inbox }
        return .path(acct.maildir)
    }

    /// The payload-free built-ins. A Flock (`.kind`) is not a SavedSearch
    /// (undeletable, no chip/text definition), so — like Fallen/Snoozed — it
    /// has its own arm above instead of a stored entry. Scheduled has no
    /// notmuch view (MessageListView swaps in ScheduledListView) → inbox.
    private func builtInQuery(_ route: SidebarRoute) -> NotmuchQuery {
        switch route {
        case .unread:  return .tag("unread")
        case .flagged: return .tag("flagged")
        case .spam:    return .tag("spam")
        case .snoozed: return .tag("snoozed")
        // The built-in Fallen nest (BACKUPS.md §2.2) — not a SavedSearch
        // entry (it's not user-deletable/renamable and has no chip/text
        // definition), so it gets a `switch` arm like the other built-ins.
        case .fallen:  return .tag(FallenEngine.fallenTag)
        case .reminders:
            // Plain reminders touch no tags (by design), so the smart mailbox is
            // an id-list query straight from the store. Empty list → a term that
            // can never match (an empty freeText would mean "everything").
            let ids = reminderMessageIDs
            guard !ids.isEmpty else { return .freeText("id:vireo-no-pending-reminders") }
            return .freeText("(" + ids.sorted().map(NotmuchClient.idTerm).joined(separator: " or ") + ")")
        case .all:     return .freeText("*")
        default:       return .inbox
        }
    }

    // MARK: - The effective query (selection ∧ search ∧ filters)

    /// The selected sidebar item, narrowed by the compiled search terms, the
    /// quick filters, and the all-mail nest folder guard — see the doc on
    /// `AppState.effectiveQuery`.
    var effectiveQuery: NotmuchQuery {
        let terms = searchTerms
        var q = terms.isEmpty ? selectedQuery : selectedQuery.and(.freeText(terms))
        // Quick filters with a query term (Unread/Flagged/Attachments) narrow
        // the QUERY, not just the loaded rows: client-side filtering inside the
        // 2000-row window silently dropped older matches — an Unread view of 12
        // under a truthful badge of 49. (Multiple-message threads stays
        // client-side: "multi-message conversation" isn't a notmuch term.) The
        // list reloads on toggle automatically — these terms are part of reloadKey.
        if !listFilterTerms.isEmpty {
            q = q.and(.freeText(listFilterTerms.joined(separator: " and ")))
        }
        // All-mail nests are scoped to live mail, minus the Trash/Spam FOLDERS,
        // unless the query names a location explicitly — see `allMailScopeClause`
        // for why both halves are needed.
        if isAllMailView, let scope = allMailScopeClause(unless: q.string) {
            q = q.and(.freeText(scope))
        }
        return q
    }

    /// Whether the selection is an all-mail view the live-scope guard applies to:
    /// - a nest that isn't Inbox Only;
    /// - a Flock — all-mail nests too, and the ONLY thing narrowing them is this
    ///   guard: a `kind/*` tag survives the message's files, so without the live
    ///   clause a Flock badges Vault ghosts over an empty inbox;
    /// - a Nest-group union view whenever any member is all-mail (a member's
    ///   stray Trash-folder copy must not haunt the group any more than it may
    ///   haunt the nest itself).
    private var isAllMailView: Bool {
        switch sidebarSelection {
        case .saved?:
            return savedSearches.first(where: { $0.route == sidebarSelection }).map { !$0.inboxOnly } ?? false
        case .kind?:
            return true
        case .nestGroup(let name)?:
            return savedSearches.contains(where: { $0.group == name && !$0.inboxOnly })
        default:
            return false
        }
    }

    /// The scope every all-mail view (nests, Flocks, nest groups) narrows to —
    /// nil when the query already targets locations explicitly (the user's
    /// `folder:`/`path:` beats the guard) or there is nothing to narrow with.
    ///
    /// Two halves, both required:
    ///
    /// 1. A POSITIVE live-maildir clause. The Vault (BACKUPS.md §2.1) hardlinks
    ///    message files into `Vault/<account-maildir>/…` *inside the notmuch
    ///    database root*, so a message whose live files were expunged lives on in
    ///    the index — still tagged `unread`, still carrying its `kind/*` tag.
    ///    Folder-scoped views (accounts, groups, mailboxes) never saw those
    ///    ghosts because `Vault/x/INBOX` is not `x/INBOX`; tag-scoped views did,
    ///    which is how a Flock could badge 3 unread over an empty inbox. Requiring
    ///    a file under a live account maildir restores the symmetry.
    ///    NOT expressible as `not path:"Vault/**"`: the Vault hardlinks nearly
    ///    every message, so a negative clause would blank the whole mailbox.
    /// 2. The Trash/Spam/Sent folder exclusion. Tag exclusions already hide tagged
    ///    mail; this closes the tag/folder-disagreement gap (a stranded move left
    ///    a Trash file untagged and it haunted a nest as phantom unread).
    ///    Sent is excluded on purpose: nests are about mail you RECEIVE. Your own
    ///    sent messages match nest terms constantly (the screener tags you `known`,
    ///    your subjects match subject chips) — but a sent message still surfaces
    ///    through its THREAD whenever someone replies, because the inbound reply is
    ///    what matches the query. Standalone outbound mail stays in Sent.
    func allMailScopeClause(unless query: String) -> String? {
        guard !query.contains("folder:"), !query.contains("path:") else { return nil }
        return Self.allMailScopeClause(maildirs: accounts.map(\.maildir),
                                       excluding: trashPaths() + junkPaths() + sentPaths())
    }

    // MARK: - Pure cores (nonisolated statics — tests pin these)

    /// Pure core of `allMailScopeClause(unless:)`. `maildirs` = the configured
    /// accounts' maildir names (the live trees under the notmuch root, siblings of
    /// `Vault/`); `excluding` = their trash/junk/sent folder paths. Returns nil
    /// when there is nothing to narrow with — an account-less first run must not
    /// synthesize a clause that matches nothing and hides every message.
    nonisolated static func allMailScopeClause(maildirs: [String], excluding paths: [String]) -> String? {
        var clauses: [String] = []
        // Sorted + de-duplicated so the clause is stable across launches: it lands
        // in `reloadKey`, and a reordered query would churn the list for nothing.
        let dirs = Set(maildirs.filter { !$0.isEmpty }).sorted()
        if !dirs.isEmpty {
            clauses.append("(" + dirs.map { "path:\"\($0)/**\"" }.joined(separator: " or ") + ")")
        }
        if !paths.isEmpty {
            clauses.append("not (" + paths.map { "folder:\"\($0)\"" }.joined(separator: " or ") + ")")
        }
        return clauses.isEmpty ? nil : clauses.joined(separator: " and ")
    }

    /// Pure core of `AppState.isSpamContext` (tests pin it): `junkPaths` = the
    /// accounts' junk-role folder paths.
    nonisolated static func isSpamContext(_ route: SidebarRoute?, junkPaths: [String]) -> Bool {
        switch route {
        case .spam?:                       return true
        case .folder(let path)?:           return junkPaths.contains(path)
        case .groupFolder(let common, _)?: return common == .junk
        default:                           return false
        }
    }

    /// Pure core of `AppState.isTrashContext` (tests pin it): `trashPaths` = the
    /// accounts' trash-role folder paths.
    nonisolated static func isTrashContext(_ route: SidebarRoute?, trashPaths: [String]) -> Bool {
        switch route {
        case .folder(let path)?:           return trashPaths.contains(path)
        case .groupFolder(let common, _)?: return common == .trash
        default:                           return false
        }
    }

    /// Pure core (tests pin it) — the Not Spam rescue selector's spam-side arm;
    /// see the doc on `AppState.notSpamClause()`.
    nonisolated static func notSpamClause(inboxClause: String, junkPaths: [String],
                                          trashPaths: [String] = []) -> String {
        var clauses = ["tag:spam"]
        if !inboxClause.isEmpty { clauses.append("(\(inboxClause))") }
        clauses += junkPaths.map { "folder:\"\($0)\"" }
        // Externally-deleted copies too (a phone delete lands in the server Trash
        // with NO `deleted` tag): the decision must still FIND them so it teaches
        // — applySpamLabel keeps them buried (owner ruling 2026-07-22, extending
        // the 2026-07-17 "teach, don't restore" ruling to external deletes).
        clauses += trashPaths.map { "folder:\"\($0)\"" }
        return "(\(clauses.joined(separator: " or ")))"
    }

    /// Pure core (tests pin it) — `tag:deleted` plus the trash-role folder arms;
    /// see the doc on `AppState.trashSideClause()`.
    nonisolated static func trashSideClause(trashPaths: [String]) -> String {
        let arms = ["tag:deleted"] + trashPaths.map { "folder:\"\($0)\"" }
        return "(" + arms.joined(separator: " or ") + ")"
    }

    /// What the query layer may see of the typed text: a trailing IN-PROGRESS
    /// `field:` token is dropped entirely — while composing "from:jess…" the
    /// list holds its last stable query instead of re-querying a half-typed
    /// regex at every pause (the visible row-count flapping: 2000 → 1072 → 0
    /// → 2000). The token joins the query when it completes: chip accept,
    /// Enter, or a trailing space. Bare words still live-narrow after the
    /// pause — that's search-as-you-type. Raw syntax (parens/quotes/regex/
    /// operators) passes through untouched: token-stripping could unbalance it.
    nonisolated static func stableQueryText(_ text: String) -> String {
        guard !SearchSuggestionEngine.isRawQuerySyntax(text) else { return text }
        let token = SearchSuggestionEngine.lastToken(of: text)
        guard token.contains(":") else { return text }
        return SearchSuggestionEngine.head(of: text).trimmingCharacters(in: .whitespaces)
    }
}

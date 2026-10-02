import Foundation

/// Notmuch query mapping, extracted from AppState (decomposition cut #12a):
/// sidebar item id → query, the effective-query assembly (search narrowing,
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
    /// Nest groups (visual grouping; a `nestgroup:` selection unions the
    /// members' stored compiled queries at resolve time — never stored).
    let nestGroups: [NestGroup]
    let sidebarSelection: String?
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
        // the per-account folder rows in query(forSidebarID:), or the group's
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
        // query(forSidebarID:) directly and keep the stored snapshot.
        if let active = activeSavedSearch,
           let saved = savedSearches.first(where: { $0.uuid == active }),
           sidebarSelection == saved.id {
            // A nest's terms live in the search bar; the scope is all mail —
            // unless the nest is marked Inbox Only, which narrows the scope.
            return saved.inboxOnly ? .tag("inbox") : .freeText("*")
        }
        return query(forSidebarID: sidebarSelection)
    }

    /// Map any sidebar item id to its notmuch query (so actions can target a
    /// right-clicked row, not just the active selection).
    func query(forSidebarID id: String?) -> NotmuchQuery {
        // A specific account folder: "folder:<maildir>/<relpath>". Junk/Trash
        // folder views show their PHYSICAL contents — their mail carries the
        // very tags (`spam`/`deleted`) the standard exclusions strip, which is
        // why clicking Spam used to show an empty pane over thousands of
        // messages (2026-07-14). folderContents names both tags to lift that.
        if let sel = id, sel.hasPrefix("folder:") {
            let path = String(sel.dropFirst("folder:".count))
            if junkPaths().contains(path) || trashPaths().contains(path) {
                return .folderContents(path)
            }
            return .folder(path)
        }
        // A SYNTHETIC container (0.0.74): an IMAP `\Noselect` parent that holds
        // subfolders but no maildir of its own, so there is nothing for
        // `folder:` to match. `path:…/**` is recursive — "everything filed
        // under Work" — which is the only honest reading of a row that has no
        // mail of its own. A REAL parent deliberately stays non-recursive
        // above: clicking "Work" in Gmail shows mail labelled Work, not
        // Work/Clients.
        if let sel = id, sel.hasPrefix("vfolder:") {
            return .path(String(sel.dropFirst("vfolder:".count)))
        }
        // A saved search: its stored query IS the mailbox (narrowed to the
        // inbox when the nest is marked Inbox Only — badges and Mark All as
        // Read must agree with what the list shows).
        if let sel = id, sel.hasPrefix("saved:"),
           let saved = savedSearches.first(where: { $0.id == sel }) {
            let base = NotmuchQuery.freeText(saved.query)
            return saved.inboxOnly ? base.and(.tag("inbox")) : base
        }
        // A Flock: the built-in mail-kind nests. `kind:<slug>` → its `kind/<slug>`
        // tag. Not a SavedSearch (undeletable, no chip/text definition), so — like
        // Fallen/Snoozed — it gets its own arm instead of a stored entry.
        if let sel = id, sel.hasPrefix("kind:"),
           let kind = MailKind(rawValue: String(sel.dropFirst("kind:".count))) {
            return .tag(kind.tag)
        }
        // A Nest group: the members' stored compiled queries, unioned at
        // resolve time (each arm keeps its own Inbox Only narrowing, so the
        // union agrees with the members' badges and Mark All as Read). An
        // EXISTING but member-less group resolves to a never-matching id term
        // (the Reminders empty-list idiom) — an empty list is the truthful
        // view of an empty group; the inbox fallback below stays reserved for
        // a STALE id (group deleted on another launch).
        if let sel = id, sel.hasPrefix("nestgroup:") {
            let name = String(sel.dropFirst("nestgroup:".count))
            if nestGroups.contains(where: { $0.name == name }) {
                let members = savedSearches.filter { $0.group == name }
                guard !members.isEmpty else { return .freeText("id:vireo-empty-nest-group") }
                return .anyOf(members.map { member in
                    let base = NotmuchQuery.freeText(member.query)
                    return member.inboxOnly ? base.and(.tag("inbox")) : base
                })
            }
            return .inbox   // stale selection — the deleted-folder/nest rule
        }
        // A group's common folder, unioned across members: "gfolder:<Common>:<group>".
        if let sel = id, sel.hasPrefix("gfolder:") {
            let rest = sel.dropFirst("gfolder:".count)
            if let colon = rest.firstIndex(of: ":"),
               let common = CommonFolder(rawValue: String(rest[..<colon])),
               let group = resolveGroup(String(rest[rest.index(after: colon)...])) {
                return query(forGroup: group, common: common)
            }
        }
        switch id {
        case "unread":  return .tag("unread")
        case "flagged": return .tag("flagged")
        case "spam":    return .tag("spam")
        case "snoozed": return .tag("snoozed")
        // The built-in Fallen nest (BACKUPS.md §2.2) — not a SavedSearch
        // entry (it's not user-deletable/renamable and has no chip/text
        // definition), so it gets a `switch` arm like the other built-ins.
        case "fallen": return .tag(FallenEngine.fallenTag)
        case "reminders":
            // Plain reminders touch no tags (by design), so the smart mailbox is
            // an id-list query straight from the store. Empty list → a term that
            // can never match (an empty freeText would mean "everything").
            let ids = reminderMessageIDs
            guard !ids.isEmpty else { return .freeText("id:vireo-no-pending-reminders") }
            return .freeText("(" + ids.sorted().map(NotmuchClient.idTerm).joined(separator: " or ") + ")")
        case "all":     return .freeText("*")
        case "inbox", .none: return .inbox
        case .some(let id):
            if id.hasPrefix("group:"), let group = resolveGroup(String(id.dropFirst("group:".count))) {
                let paths = group.accounts
                    .compactMap { addr in accounts.first(where: { $0.id == addr })?.maildir }
                    .map { NotmuchQuery.path($0) }
                return paths.isEmpty ? .inbox : .anyOf(paths)
            }
            if let acct = accounts.first(where: { $0.id == id }) { return .path(acct.maildir) }
            return .inbox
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
        if let sel = sidebarSelection, sel.hasPrefix("saved:"),
           let saved = savedSearches.first(where: { $0.id == sel }),
           !saved.inboxOnly,
           let scope = allMailScopeClause(unless: q.string) {
            q = q.and(.freeText(scope))
        }
        // Flocks are all-mail nests too, and the ONLY thing narrowing them is this
        // guard — a `kind/*` tag survives the message's files, so without the live
        // clause a Flock badges Vault ghosts over an empty inbox.
        if let sel = sidebarSelection, sel.hasPrefix("kind:"),
           let scope = allMailScopeClause(unless: q.string) {
            q = q.and(.freeText(scope))
        }
        // A Nest-group union view is an all-mail view whenever any member is —
        // same guard (a member's stray Trash-folder copy must not haunt the
        // group any more than it may haunt the nest itself).
        if let sel = sidebarSelection, sel.hasPrefix("nestgroup:") {
            let name = String(sel.dropFirst("nestgroup:".count))
            if savedSearches.contains(where: { $0.group == name && !$0.inboxOnly }),
               let scope = allMailScopeClause(unless: q.string) {
                q = q.and(.freeText(scope))
            }
        }
        return q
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
    nonisolated static func isSpamContext(_ id: String?, junkPaths: [String]) -> Bool {
        guard let id else { return false }
        if id == "spam" { return true }
        if id.hasPrefix("folder:") {
            return junkPaths.contains(String(id.dropFirst("folder:".count)))
        }
        if id.hasPrefix("gfolder:") {
            let rest = id.dropFirst("gfolder:".count)
            if let colon = rest.firstIndex(of: ":") {
                return CommonFolder(rawValue: String(rest[..<colon])) == .junk
            }
        }
        return false
    }

    /// Pure core of `AppState.isTrashContext` (tests pin it): `trashPaths` = the
    /// accounts' trash-role folder paths.
    nonisolated static func isTrashContext(_ id: String?, trashPaths: [String]) -> Bool {
        guard let id else { return false }
        if id.hasPrefix("folder:") {
            return trashPaths.contains(String(id.dropFirst("folder:".count)))
        }
        if id.hasPrefix("gfolder:") {
            let rest = id.dropFirst("gfolder:".count)
            if let colon = rest.firstIndex(of: ":") {
                return CommonFolder(rawValue: String(rest[..<colon])) == .trash
            }
        }
        return false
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

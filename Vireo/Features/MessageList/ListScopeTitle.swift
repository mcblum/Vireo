import Foundation

/// Pure formatter for the compact context line shown above the message list
/// ("Inbox · All Accounts", "Marketing · All Accounts", "Search: refund") —
/// STYLEGUIDE ▸ Rows, 0.0.76. A design pass on 0.0.75 screenshots noted that
/// with All Accounts and Inbox both selected in the sidebar, nothing above the
/// list said so.
///
/// Derived entirely from state `AppState` already publishes (`sidebarSelection`,
/// `accounts`, `savedSearches`, `isExplicitSearch`, `searchText`) — no new
/// `@Published` (DESIGN's "AppState stays spare"). `MessageListView` calls
/// `title(...)` straight from its body, so the line updates the instant the
/// sidebar selection or the search bar changes. The prefix vocabulary
/// (`folder:`/`gfolder:`/`saved:`/`kind:`/`nestgroup:`/…) mirrors
/// `QueryBuilder.query(forSidebarID:)` so the two never disagree about what a
/// selection means.
enum ListScopeTitle {
    /// One resolved scope: the mailbox/view name, and — when the view isn't
    /// already account-specific — the account scope narrowing it.
    struct Scope: Equatable {
        let mailboxName: String
        let accountScope: String?

        var display: String {
            guard let accountScope else { return mailboxName }
            return "\(mailboxName) \u{00B7} \(accountScope)"
        }
    }

    /// The line to show above the list. A live, deliberate search always wins —
    /// the query IS the view, so naming the folder/account underneath it would
    /// be stale context from before the search started. A selected Nest also
    /// occupies the search bar, but `isExplicitSearch` (AppState) already
    /// excludes that case — it's still browsing, not searching.
    static func title(sidebarSelection: String?, isExplicitSearch: Bool, searchText: String,
                      accounts: [Account], savedSearches: [SavedSearch],
                      allAccountsLabel: String) -> String {
        if isExplicitSearch {
            let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Search" : "Search: \(trimmed)"
        }
        return scope(sidebarSelection: sidebarSelection, accounts: accounts,
                    savedSearches: savedSearches, allAccountsLabel: allAccountsLabel).display
    }

    /// The scope for any sidebar item id (not just the active selection) — kept
    /// separate from `title(...)` so tests can pin the resolved parts, not just
    /// the joined string.
    static func scope(sidebarSelection id: String?, accounts: [Account],
                      savedSearches: [SavedSearch], allAccountsLabel: String) -> Scope {
        if let sel = id, sel.hasPrefix("kind:"),
           let kind = MailKind(rawValue: String(sel.dropFirst("kind:".count))) {
            // Flocks are all-mail nests (QueryBuilder's allMailScopeClause guard) —
            // always account-unscoped.
            return Scope(mailboxName: kind.title, accountScope: allAccountsLabel)
        }
        if let sel = id, sel.hasPrefix("saved:"),
           let saved = savedSearches.first(where: { $0.id == sel }) {
            return Scope(mailboxName: saved.name, accountScope: allAccountsLabel)
        }
        if let sel = id, sel.hasPrefix("nestgroup:") {
            return Scope(mailboxName: String(sel.dropFirst("nestgroup:".count)), accountScope: allAccountsLabel)
        }
        if let sel = id, sel.hasPrefix("gfolder:") {
            let rest = sel.dropFirst("gfolder:".count)
            if let colon = rest.firstIndex(of: ":") {
                let common = String(rest[..<colon])
                let group = String(rest[rest.index(after: colon)...])
                return Scope(mailboxName: common, accountScope: group)
            }
        }
        if let sel = id, sel.hasPrefix("folder:") {
            return folderScope(path: String(sel.dropFirst("folder:".count)), accounts: accounts)
        }
        if let sel = id, sel.hasPrefix("vfolder:") {
            return folderScope(path: String(sel.dropFirst("vfolder:".count)), accounts: accounts)
        }
        if let sel = id, sel.hasPrefix("group:") {
            return Scope(mailboxName: "All Mail", accountScope: String(sel.dropFirst("group:".count)))
        }
        if let sel = id, let builtin = builtInTitle(sel) {
            return Scope(mailboxName: builtin, accountScope: allAccountsLabel)
        }
        if let sel = id, let account = accounts.first(where: { $0.id == sel }) {
            // Selecting an account bare shows all of ITS mail, not just its
            // inbox (QueryBuilder maps it to `.path(acct.maildir)`).
            return Scope(mailboxName: "All Mail", accountScope: account.displayName)
        }
        // nil selection, or any id this app doesn't recognize — QueryBuilder's
        // own default arm (`case "inbox", .none: return .inbox`).
        return Scope(mailboxName: "Inbox", accountScope: allAccountsLabel)
    }

    /// A `folder:`/`vfolder:` id's path is `<accountMaildir>/<relativePath…>` —
    /// resolve the owning account (the account-scope half) and tidy the leaf
    /// name through `MailFolder.canonicalize` the same way `MailFolder.classify`
    /// does ("INBOX" → "Inbox"), so a role folder reads identically here and in
    /// the sidebar tree.
    private static func folderScope(path: String, accounts: [Account]) -> Scope {
        let leafRaw = path.split(separator: "/").last.map(String.init) ?? path
        let leaf = MailFolder.canonicalize(leafRaw)?.rawValue ?? leafRaw
        let account = accounts.first { path == $0.maildir || path.hasPrefix($0.maildir + "/") }
        return Scope(mailboxName: leaf, accountScope: account?.displayName)
    }

    /// The smart mailboxes and other built-in ids that carry no account/folder
    /// prefix — always account-unscoped (they already span every account).
    private static func builtInTitle(_ id: String) -> String? {
        switch id {
        case "inbox":     return "Inbox"
        case "unread":    return "Unread"
        case "flagged":   return "Flagged"
        case "spam":      return "Spam"
        case "all":       return "All Mail"
        case "snoozed":   return "Snoozed"
        case "reminders": return "Reminders"
        case "scheduled": return "Scheduled"
        case "fallen":    return "Fallen"
        default:          return nil
        }
    }
}

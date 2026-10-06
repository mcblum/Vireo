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
/// sidebar selection or the search bar changes. It switches over the same
/// `SidebarRoute` cases `QueryBuilder.query(for:)` does, so the two never
/// disagree about what a selection means.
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
    static func title(sidebarSelection: SidebarRoute?, isExplicitSearch: Bool, searchText: String,
                      accounts: [Account], savedSearches: [SavedSearch],
                      allAccountsLabel: String) -> String {
        if isExplicitSearch {
            let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Search" : "Search: \(trimmed)"
        }
        return scope(sidebarSelection: sidebarSelection, accounts: accounts,
                    savedSearches: savedSearches, allAccountsLabel: allAccountsLabel).display
    }

    /// The scope for any sidebar route (not just the active selection) — kept
    /// separate from `title(...)` so tests can pin the resolved parts, not just
    /// the joined string.
    static func scope(sidebarSelection route: SidebarRoute?, accounts: [Account],
                      savedSearches: [SavedSearch], allAccountsLabel: String) -> Scope {
        // nil selection, or any id this app doesn't recognize — QueryBuilder's
        // own fallback (`query(for:)` → `.inbox`).
        let inbox = Scope(mailboxName: "Inbox", accountScope: allAccountsLabel)
        guard let route else { return inbox }
        switch route {
        case .kind(let kind):
            // Flocks are all-mail nests (QueryBuilder's allMailScopeClause guard) —
            // always account-unscoped.
            return Scope(mailboxName: kind.title, accountScope: allAccountsLabel)
        case .saved:
            guard let saved = savedSearches.first(where: { $0.route == route }) else { return inbox }
            return Scope(mailboxName: saved.name, accountScope: allAccountsLabel)
        case .nestGroup(let name):
            return Scope(mailboxName: name, accountScope: allAccountsLabel)
        case .groupFolder(let common, let group):
            return Scope(mailboxName: common.rawValue, accountScope: group)
        case .folder(let path), .vfolder(let path):
            return folderScope(path: path, accounts: accounts)
        case .group(let name):
            return Scope(mailboxName: "All Mail", accountScope: name)
        case .account(let id):
            // Selecting an account bare shows all of ITS mail, not just its
            // inbox (QueryBuilder maps it to `.path(acct.maildir)`).
            guard let account = accounts.first(where: { $0.id == id }) else { return inbox }
            return Scope(mailboxName: "All Mail", accountScope: account.displayName)
        default:
            return Scope(mailboxName: builtInTitle(route), accountScope: allAccountsLabel)
        }
    }

    /// A `.folder`/`.vfolder` route's path is `<accountMaildir>/<relativePath…>` —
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

    /// The smart mailboxes and other built-in routes that carry no account/folder
    /// payload — always account-unscoped (they already span every account).
    private static func builtInTitle(_ route: SidebarRoute) -> String {
        switch route {
        case .unread:    return "Unread"
        case .flagged:   return "Flagged"
        case .spam:      return "Spam"
        case .all:       return "All Mail"
        case .snoozed:   return "Snoozed"
        case .reminders: return "Reminders"
        case .scheduled: return "Scheduled"
        case .fallen:    return "Fallen"
        default:         return "Inbox"
        }
    }
}

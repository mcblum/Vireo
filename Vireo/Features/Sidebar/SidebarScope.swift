import SwiftUI

/// Which account or group the sidebar's current selection is INSIDE — the
/// context whose folders the MAILBOXES section is showing ("All Accounts"
/// while `gfolder:Inbox:All Accounts` is selected, an account while one of its
/// folders is).
///
/// This is NOT new state. The scope is encoded in the `sidebarSelection` route
/// (`.groupFolder`, `.folder`, `.vfolder`, `.group`, `.account`); this type only
/// reads it back out, so the Folders section (`folderContext`) and the ACCOUNTS
/// rows' scope marking (`SidebarRowState.scope`) can never disagree about where
/// you are. Query semantics are untouched — `QueryBuilder.query(for:)` is
/// the only reader of the selection that decides what the list shows.
enum SidebarScope: Hashable {
    /// A real account group, or the built-in "All Accounts" pseudo-group
    /// (`AppState.allAccountsName`) — both resolve through `resolvedGroup`.
    case group(String)
    /// One account, by `Account.id`.
    case account(String)

    /// The scope a selection implies, or nil for an UNSCOPED selection
    /// (a nest, a Flock, Snoozed, a smart mailbox — they search every account).
    /// - `.folder` / `.vfolder` → the account owning the maildir (first path segment)
    /// - `.group(name)` / `.groupFolder(_, name)` → that group, if it exists
    /// - `.account(id)` → that account, if it is configured
    ///
    /// - Parameters:
    ///   - accountIDByMaildir: maildir → account id, for every configured account.
    ///   - groupNames: every resolvable group name, INCLUDING "All Accounts".
    static func from(selection: SidebarRoute?,
                     accountIDByMaildir: [String: String],
                     groupNames: Set<String>) -> SidebarScope? {
        switch selection {
        case .account(let id)?:
            return accountIDByMaildir.values.contains(id) ? .account(id) : nil
        case .folder?, .vfolder?:
            return selection?.folderMaildir.flatMap { accountIDByMaildir[$0] }.map { .account($0) }
        case .group(let name)?, .groupFolder(_, let name)?:
            return groupNames.contains(name) ? .group(name) : nil
        default:
            return nil
        }
    }
}

extension SidebarScope {
    /// The scope `state`'s current selection implies — `from(selection:…)`
    /// fed from the live accounts and groups (plus "All Accounts").
    @MainActor static func current(in state: AppState) -> SidebarScope? {
        let maildirs = Dictionary(state.accounts.map { ($0.maildir, $0.id) },
                                  uniquingKeysWith: { first, _ in first })
        var names = Set(state.groups.map(\.name))
        names.insert(AppState.allAccountsName)
        return from(selection: state.sidebarSelection, accountIDByMaildir: maildirs, groupNames: names)
    }
}

/// How a sidebar row is marked (2026-10-02, the styling-only sidebar pass).
/// ONE rule for every navigable row (ACCOUNTS rows and destination rows
/// alike): a row is full strength only if it is the active destination, the
/// row that HOLDS the selection (the current scope), or under the mouse.
/// Every other navigable row is `.inactive` and dims its label and icon to
/// `Theme.sidebarInactiveScopeOpacity`. No fills, no bars, no accent: the
/// "you are here" reads by contrast, and exactly one destination is active
/// app-wide, so dimming applies across every section, not per section.
enum SidebarRowState: Equatable {
    /// The row the list is showing (Inbox, Sent, a folder, a nest, a flock,
    /// a smart mailbox — or an account/group row itself). Drawn like an
    /// unmarked row at full strength; VoiceOver hears "selected".
    case active
    /// The row that holds the selection without being it: the account /
    /// group / All Accounts row whose folders are showing, or a COLLAPSED
    /// parent (account group, nest group, folder) whose hidden children hold
    /// the active row — it stands in for it. Full strength, no other mark.
    case scope
    /// A navigable row that is neither, while something is selected: dimmed.
    case inactive
    /// Nothing is selected, or the row is not navigable (Settings, "Show N
    /// hidden", "Loading folders…"): never dimmed.
    case none

    /// The one resolver for every sidebar row.
    /// - Parameters:
    ///   - isSelected: the selection IS this row's own id.
    ///   - holdsSelection: the selection sits inside this row — its scope
    ///     (`holds(rowScope:currentScope:)`) or a collapsed parent's subtree.
    ///   - hasSelection: anything is selected at all.
    static func resolve(isSelected: Bool, holdsSelection: Bool = false,
                        hasSelection: Bool) -> SidebarRowState {
        if isSelected { return .active }
        if holdsSelection { return .scope }
        return hasSelection ? .inactive : .none
    }

    /// Whether an ACCOUNTS-section row (All Accounts, a group, an account)
    /// is the current scope. An unscoped selection (a nest, a flock, a smart
    /// mailbox) has no scope, so every ACCOUNTS row is then `.inactive`.
    /// - Parameter collapsedMemberIDs: a COLLAPSED account group's member
    ///   account ids (empty when expanded, or for non-group rows) — the
    ///   collapsed group stands in for a member account that is the scope.
    static func holds(rowScope: SidebarScope, currentScope: SidebarScope?,
                      collapsedMemberIDs: [String] = []) -> Bool {
        if rowScope == currentScope { return true }
        if case .account(let id)? = currentScope { return collapsedMemberIDs.contains(id) }
        return false
    }

    /// The label/icon opacity for a row. Counts are never dimmed (callers
    /// apply this to the label and icon only). Hover lifts an inactive row to
    /// full strength, so it never feels disabled.
    static func contentOpacity(state: SidebarRowState, isHovering: Bool) -> Double {
        (state == .inactive && !isHovering) ? Theme.sidebarInactiveScopeOpacity : 1
    }

    /// Label weight: semibold ("bold") means unread mail waits there — on any
    /// row, active or not; otherwise the full-strength rows (active, scope)
    /// read medium and everything else regular (owner, 2026-10-02). Weight
    /// changes neither row height nor the count column (the count is a
    /// separate trailing view; the label's line height is weight-independent).
    static func labelWeight(isUnread: Bool, isActiveOrScope: Bool) -> Font.Weight {
        if isUnread { return .semibold }
        return isActiveOrScope ? .medium : .regular
    }

    /// Whether this state is one of the full-strength marks.
    var isActiveOrScope: Bool { self == .active || self == .scope }
}

import Foundation

/// What a sidebar row's trailing number counts — drives both its visual
/// treatment and its default `.help()` tooltip (STYLEGUIDE ▸ Sidebar counts,
/// 0.0.76). A design pass flagged that an isolated number beside a row
/// ("Transactional 89") has no obvious meaning on its own.
///
/// `.unread` is what the mailbox counts are — a scope's Inbox, Nests, and
/// Flocks all come from `UnreadCounter`'s per-item unread counts — so it
/// renders as the accent-filled capsule. Snoozed/Fallen/Scheduled/Reminders
/// count PRESENCE (how many are waiting there, read or not), so they are
/// `.total` (2026-10-02 — they used to borrow the unread pill). `.total` exists
/// so a future all-messages count (a Folder row, say) doesn't have to invent a
/// second component: it renders as a plain muted number instead, so the two
/// meanings are never visually interchangeable — "if different row kinds
/// count different things, make them look different."
///
/// `SidebarRow` (`Features/Sidebar/SidebarView.swift`) is the only caller —
/// extracted so the presentation rule is testable without hosting a view.
enum SidebarCountKind: Equatable {
    case unread
    case total

    /// Default `.help()` tooltip when a call site doesn't supply its own
    /// override (`SidebarRow.badgeHelp`) — e.g. "89 unread" / "89 messages".
    func defaultHelp(count: Int) -> String {
        switch self {
        case .unread: return "\(count) unread"
        case .total:  return "\(count) message\(count == 1 ? "" : "s")"
        }
    }

    /// Whether a row whose trailing count is `count` gets a BOLD label
    /// (2026-10-02, the sidebar-state pass: "use bold labels for unread
    /// destinations"). Only an `.unread` count above zero does — a `.total`
    /// (Snoozed, Fallen, Scheduled, Reminders count presence, not unread mail)
    /// never bolds, and neither does selection: the active row is carried by
    /// its fill and accent icon, so weight means ONE thing — unread mail waits
    /// there. This replaced the "NESTS · unread" header caption: the bold
    /// label + accent pill now say "unread" on the row itself.
    func emphasizesLabel(count: Int?) -> Bool {
        guard self == .unread, let count else { return false }
        return count > 0
    }
}

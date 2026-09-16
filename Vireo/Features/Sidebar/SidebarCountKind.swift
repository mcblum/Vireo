import Foundation

/// What a sidebar row's trailing number counts — drives both its visual
/// treatment and its default `.help()` tooltip (STYLEGUIDE ▸ Sidebar counts,
/// 0.0.76). A design pass flagged that an isolated number beside a row
/// ("Transactional 89") has no obvious meaning on its own.
///
/// `.unread` is what every count in the app is today — accounts, groups,
/// Nests, and Flocks all sum `UnreadCounter`'s per-item unread counts — so it
/// renders as the accent-filled capsule that already existed. `.total` exists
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

    /// A short, lowercase caption for a SECTION header whose rows all badge
    /// this kind — "Nests · unread" — so a Flock/Nest row's number reads as
    /// self-explanatory without a hover (reviewer note, 0.0.76: "89" alone on
    /// a Flock row didn't say what it counted). Only sections whose rows all
    /// share one `badgeKind` use this (Nests/Flocks); Accounts/Folders mix
    /// counts per row today and don't take it.
    var sectionCaption: String {
        switch self {
        case .unread: return "unread"
        case .total:  return "total"
        }
    }
}

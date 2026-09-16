import SwiftUI

/// Pure policy for how a message-list row's sender/subject differ between read
/// and unread (STYLEGUIDE ▸ Rows, 0.0.76 hierarchy pass — a design review found
/// read/unread hard to tell apart from screenshots alone). Unread text is
/// full-weight AND full-strength; read text steps back on both axes: regular
/// weight, and a reduced opacity so the row recedes without switching to
/// `Color.secondary` (a different hue ramp on some appearances, and one already
/// spoken for by the row's date/status text) — an opacity step on the same
/// primary/sender color keeps the row legible while still receding.
///
/// `ThreadRow`/`ThreadChildRow` (`Features/MessageList/MessageListView.swift`)
/// are the only callers — extracted so the read/unread rule is testable without
/// hosting a view. See `ListRowUnreadStyleTests`.
enum ListRowUnreadStyle: Equatable {
    case unread
    case read

    static func policy(isUnread: Bool) -> ListRowUnreadStyle { isUnread ? .unread : .read }

    /// Sender + subject font weight.
    var weight: Font.Weight { self == .unread ? .semibold : .regular }

    /// Opacity applied to the sender/subject color. Raised from 0.72 (Matt,
    /// 0.0.76 dev build: "there's so little contrast it's hard to read") — the
    /// weight change (semibold → regular) carries most of the read/unread
    /// distinction now; opacity is just a small nudge on top of it.
    var textOpacity: Double { self == .unread ? 1.0 : 0.90 }
}

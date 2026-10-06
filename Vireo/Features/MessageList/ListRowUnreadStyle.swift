import SwiftUI

/// Pure policy for how a message-list row's sender/subject differ between read
/// and unread (STYLEGUIDE ▸ Rows ▸ Thread row anatomy).
///
/// - **Unread:** a **bold** sender (the row's headline), a **semibold**
///   subject (one step below, so the sender still leads), full-strength
///   color, and the accent unread dot as a second, non-weight cue.
/// - **Read:** regular sender AND subject, no dot, and a small opacity step on
///   the same primary/sender color — never `Color.secondary` (a different hue
///   ramp on some appearances, and one already spoken for by the row's
///   date/status text).
///
/// Weight never changes the row's height (SF line height is weight-invariant
/// and the table's row height is fixed), and the dot always occupies its
/// fixed leading slot — `.clear` when read — so text never shifts when a row
/// is read. Callers resolve `isUnread` AFTER the optimistic read overlay
/// (`ThreadSummary.markedRead()` / `ParsedMessage.markedRead()`), so marking a
/// row read un-bolds it at once.
///
/// `ThreadRow`/`ThreadChildRow` (`Features/MessageList/ThreadRow.swift`, `ThreadChildRow.swift`)
/// and `Theme.listSender` are the only callers — extracted so the rule is
/// testable without hosting a view. See `ListRowUnreadStyleTests`.
enum ListRowUnreadStyle: Equatable {
    case unread
    case read

    static func policy(isUnread: Bool) -> ListRowUnreadStyle { isUnread ? .unread : .read }

    /// The sender line's weight: bold unread, regular read.
    var senderWeight: Font.Weight { self == .unread ? .bold : .regular }

    /// The subject's weight: semibold unread (a step under the bold sender,
    /// so the person stays the headline), regular read.
    var subjectWeight: Font.Weight { self == .unread ? .semibold : .regular }

    /// The accent dot in the row's fixed leading slot. The slot is always laid
    /// out; this only says whether it's painted.
    var showsDot: Bool { self == .unread }

    /// Opacity applied to the sender/subject color. Raised from 0.72 (Matt,
    /// 0.0.76 dev build: "there's so little contrast it's hard to read") — the
    /// weight change carries most of the read/unread distinction; opacity is
    /// just a small nudge on top of it.
    var textOpacity: Double { self == .unread ? 1.0 : 0.90 }
}

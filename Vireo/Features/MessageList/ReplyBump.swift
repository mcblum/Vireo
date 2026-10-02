import Foundation

/// The Gmail-style reply bump's pure core (extracted from MessageListView so
/// it is testable — DESIGN.md ▸ "Pure logic is `nonisolated static` with test
/// pins").
///
/// notmuch dates a thread by its newest message MATCHING the query. Your own
/// replies are never in an INBOX folder (and never tagged `inbox`), so in any
/// inbox view a thread you just replied to sorts at its newest *received*
/// message — below notifications that arrived after you replied. The list lifts
/// such threads to your reply's time (and a fired snooze/reminder lifts an
/// unread thread to its wake time), then sorts.
enum ReplyBump {

    /// Does this list query want the bump? Any view scoped to the inbox: the
    /// tag-based inbox (`tag:inbox` — plain Inbox, Inbox-Only nests, searches
    /// narrowing either) AND the folder-based one — a group's/All Accounts'
    /// Inbox and an account's INBOX folder row render `folder:"<acct>/INBOX"`,
    /// never `tag:inbox` (QueryBuilder.query(forGroup:common:)). The folder form
    /// is matched only as a TOP-LEVEL INBOX (`<maildir>/INBOX`, maildir names
    /// carry no '/'), so a nested `INBOX/Receipts` folder view does not qualify.
    nonisolated static func applies(toQuery query: String) -> Bool {
        if query.contains("tag:inbox") { return true }
        return query.range(of: #"folder:"[^"/]+/INBOX""#,
                           options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// One thread, lifted to the later of its newest sent reply and its
    /// unread-since-wake time — never moved earlier (dates are only lifted).
    nonisolated static func bumped(_ t: ThreadSummary,
                                   sentDates: [String: Date],
                                   wakeDates: [String: Date],
                                   now: Date = Date()) -> ThreadSummary {
        let sent = sentDates[t.threadID]
        let wake = t.isUnread ? wakeDates[t.topMessageID] : nil
        guard let lift = [sent, wake].compactMap({ $0 }).max(), lift > t.date else { return t }
        return t.withDate(lift, now: now)
    }

    /// Order threads by date per the sort preference.
    nonisolated static func sorted(_ list: [ThreadSummary], newestFirst: Bool) -> [ThreadSummary] {
        newestFirst ? list.sorted { $0.date > $1.date } : list.sorted { $0.date < $1.date }
    }

    /// Replace the row at `index` with `updated`. A row whose DATE moved (a
    /// fresh reply, a new message, a bump) must move with it — an in-place
    /// replace left it at its old position until the next full reload.
    nonisolated static func replacing(_ threads: [ThreadSummary], at index: Int,
                                      with updated: ThreadSummary,
                                      newestFirst: Bool) -> [ThreadSummary] {
        var out = threads
        guard out[index].date != updated.date else {
            out[index] = updated   // same date → same slot (flags/unread/count changes)
            return out
        }
        out.remove(at: index)
        // Insert at its sorted slot; every other row keeps its relative order.
        let slot = out.firstIndex { newestFirst ? $0.date < updated.date : $0.date > updated.date }
            ?? out.endIndex
        out.insert(updated, at: slot)
        return out
    }
}

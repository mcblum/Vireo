import Foundation

/// One row in the message list. `notmuch search --format=json` summarizes by
/// THREAD — `authors` is a preformatted display string, not structured
/// addresses — so this is the honest shape of a list item.
///
/// Full per-message detail (structured From/To, body) comes from `notmuch show`
/// (→ `Message`) when a thread is opened in the reader.
struct ThreadSummary: Identifiable, Hashable {
    let threadID: String        // notmuch thread id (for a future thread view)
    let topMessageID: String    // bare message id (no "id:" prefix) opened in the reader
    let authors: String         // "Alice, Bob" — notmuch's preformatted author list
    let subject: String
    let date: Date              // from unix `timestamp`
    let dateRelative: String    // notmuch's own "Yest. 21:28" rendering
    let tags: [String]
    let matched: Int
    let total: Int              // messages in the thread

    var isUnread: Bool { tags.contains("unread") }
    var isFlagged: Bool { tags.contains("flagged") }
    var hasAttachment: Bool { tags.contains("attachment") }
    /// The thread carries a calendar part (invite/reply/cancel) — the list
    /// row's calendar glyph. Content isn't available at row level; the `event`
    /// tag is written by the post-index retag pass (SpamPipeline.eventTagClause).
    var hasEvent: Bool { tags.contains("event") }
    /// A heuristic spam layer (rules/bogofilter) suspects this thread — the
    /// row's "Spam?" chip. The message stays in the inbox (heuristics mark,
    /// never file — the 0.0.63 posture, SpamPipeline.classificationTagPlan);
    /// the chip is the visible question the user answers with Mark as Spam /
    /// Not Spam.
    var isSuspectedSpam: Bool { tags.contains("suspected-spam") }
    /// The suspicion came from the SERVER: it filed this into Spam and Vireo
    /// pulled it back because it replies to mail you sent (ReplyRescue).
    var isServerFlaggedSpam: Bool { isSuspectedSpam && tags.contains(ReplyRescue.serverSpamTag) }
    var isInInbox: Bool { tags.contains("inbox") }
    /// The thread contains an unsent draft (notmuch mirrors the maildir `D`
    /// flag as `draft`) — the row/menu should offer "Edit Draft", not reply verbs.
    var hasDraft: Bool { tags.contains("draft") }
    /// The thread IS just an unsent draft — no received mail — so thread-level
    /// triage (archive/spam/snooze/trash) would act on the draft alone. The
    /// list menu and the Delete key then use the draft verbs (Edit / Discard)
    /// instead. A mixed thread (draft + received mail) keeps normal thread
    /// actions for its received mail.
    var isDraftOnly: Bool { hasDraft && total == 1 }

    /// List identity AND selection key. SwiftUI `List(selection:)` keys off the
    /// element `id` (NOT `.tag`), so this must be the message we want to open.
    var id: String { topMessageID }

    /// A copy with `unread` dropped — used to optimistically clear the list dot the
    /// instant a thread is opened, before notmuch commits the tag change.
    func markedRead() -> ThreadSummary {
        guard isUnread else { return self }
        return ThreadSummary(threadID: threadID, topMessageID: topMessageID, authors: authors,
                             subject: subject, date: date, dateRelative: dateRelative,
                             tags: tags.filter { $0 != "unread" }, matched: matched, total: total)
    }

    /// A copy carrying a different timestamp. notmuch dates a thread by its newest
    /// message MATCHING the query — so in the inbox a thread you just replied to
    /// still sorts at the newest *received* message (your reply isn't tagged
    /// inbox). The list bumps such threads to the reply's time, Gmail-style.
    func withDate(_ newDate: Date, now: Date = Date()) -> ThreadSummary {
        ThreadSummary(threadID: threadID, topMessageID: topMessageID, authors: authors,
                      subject: subject, date: newDate,
                      dateRelative: Self.relativeString(for: newDate, now: now),
                      tags: tags, matched: matched, total: total)
    }

    /// `dateRelative` as the list should SHOW it. Most rows carry notmuch's own
    /// rendering, which says "0 mins. ago" / "1 mins. ago" for fresh mail —
    /// normalized to "Just now" here so notmuch-rendered and client-bumped rows
    /// agree (owner, 2026-07-29).
    var dateRelativeDisplay: String {
        Self.displayNormalized(dateRelative)
    }

    static func displayNormalized(_ raw: String) -> String {
        raw == "0 mins. ago" || raw == "1 mins. ago" ? "Just now" : raw
    }

    /// A relative date in notmuch's own style ("35 mins. ago", "Today 14:02",
    /// "Yest. 17:47", "Mon. 09:12", "June 22", "2025-01-05") — so a client-side
    /// bumped row reads exactly like its notmuch-rendered neighbors.
    static func relativeString(for date: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        let interval = now.timeIntervalSince(date)
        if interval < 0 { return Self.format(date, "MMMM d") }   // future (clock skew) — just the date
        if interval < 120 { return "Just now" }   // "0 mins. ago" is weird (owner, 2026-07-29)
        if interval < 3600 {
            let mins = Int(interval / 60)
            return "\(mins) mins. ago"
        }
        if cal.isDate(date, inSameDayAs: now) { return "Today " + Self.format(date, "HH:mm") }
        if let yesterday = cal.date(byAdding: .day, value: -1, to: now),
           cal.isDate(date, inSameDayAs: yesterday) { return "Yest. " + Self.format(date, "HH:mm") }
        if interval < 7 * 86400 { return Self.format(date, "EEE.") + " " + Self.format(date, "HH:mm") }
        if cal.component(.year, from: date) == cal.component(.year, from: now) {
            return Self.format(date, "MMMM d")
        }
        return Self.format(date, "yyyy-MM-dd")
    }

    /// One formatter per pattern, made once — this runs per visible row on a
    /// bumped reload, and DateFormatter construction is the expensive part.
    private static let formatters: [String: DateFormatter] = {
        var out: [String: DateFormatter] = [:]
        for pattern in ["MMMM d", "HH:mm", "EEE.", "yyyy-MM-dd"] {
            let f = DateFormatter()
            f.dateFormat = pattern
            out[pattern] = f
        }
        return out
    }()

    private static func format(_ date: Date, _ pattern: String) -> String {
        formatters[pattern]?.string(from: date) ?? ""
    }
}

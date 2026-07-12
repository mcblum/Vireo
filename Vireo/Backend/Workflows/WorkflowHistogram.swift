import Foundation

/// The "23 messages over the last 4 days" shape MCP `test_workflow` needs
/// (WORKFLOWS.md §MCP): a compact daily breakdown of a selector's matches
/// for the last few days, plus everything older lumped into one bucket —
/// enough for Claude to phrase the impact of a workflow without dumping a
/// raw message list on Matt.
struct WorkflowHistogramBucket: Equatable {
    /// "YYYY-MM-DD", a local calendar day.
    let date: String
    let count: Int
}

struct WorkflowHistogram: Equatable {
    /// Newest first — today, yesterday, … back `recentDays.count` days.
    let recentDays: [WorkflowHistogramBucket]
    /// Matches outside the recent window (total − sum(recentDays)), never
    /// negative even if `total` was computed slightly stale.
    let olderCount: Int
}

/// The pure date-bucketing piece (tested without notmuch): calendar-day
/// strings, not relative "Nd" windows — a day boundary must mean the same
/// thing across every bucket in one histogram, not drift with the moment
/// each count() call happens to run.
enum WorkflowHistogramDates {
    /// The `days` calendar-day strings ending today, newest first. `now` and
    /// `calendar` are injectable so tests don't depend on the wall clock or
    /// the run machine's time zone.
    nonisolated static func recentDayStrings(days: Int, now: Date = Date(),
                                             calendar: Calendar = .current) -> [String] {
        guard days > 0 else { return [] }
        let df = DateFormatter()
        df.calendar = calendar
        df.timeZone = calendar.timeZone
        df.dateFormat = "yyyy-MM-dd"
        return (0..<days).compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: now).map(df.string(from:))
        }
    }
}

extension AppState {
    /// Count `selector`'s matches per calendar day for the last `days` days
    /// (newest first) plus everything older — `days` small `notmuch count`
    /// calls, background lane (never a user gesture; `test_workflow` is a
    /// dry run, so this must stay read-only and cheap). `total` is the
    /// already-known total match count, so "older" is a subtraction, not
    /// another query.
    func workflowHistogram(selector: String, total: Int, days: Int = 7) async -> WorkflowHistogram {
        var buckets: [WorkflowHistogramBucket] = []
        for dateString in WorkflowHistogramDates.recentDayStrings(days: days) {
            let daySelector = "(\(selector)) and date:\(dateString)"
            let count = (try? await notmuch.count(.freeText(daySelector), output: .messages,
                                                   lane: .background)) ?? 0
            buckets.append(.init(date: dateString, count: count))
        }
        let recentTotal = buckets.reduce(0) { $0 + $1.count }
        return WorkflowHistogram(recentDays: buckets, olderCount: max(0, total - recentTotal))
    }
}

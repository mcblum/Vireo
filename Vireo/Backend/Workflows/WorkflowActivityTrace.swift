import Foundation

/// Pure decisions for the consolidated Activity view (Settings ▸ Workflows ▸
/// Activity): which receipts a filter keeps, and how a receipt renders as one
/// compact row line. No UI, no store access — everything here is a plain
/// input→answer function so the view stays thin and the rules stay testable.
enum WorkflowActivityTrace {

    /// The Activity list's filter state — workflow (nil = all), "problems
    /// only", and a free-text query over subject/from/workflow-name/action
    /// text. Built by the view, applied entry-by-entry via `matches`.
    struct Filter {
        var workflowID: UUID? = nil
        var problemsOnly = false
        /// Already-lowercased query ("" = no text filter) — the caller
        /// normalizes once, not per entry.
        var query = ""

        init(workflowID: UUID? = nil, problemsOnly: Bool = false, query: String = "") {
            self.workflowID = workflowID
            self.problemsOnly = problemsOnly
            self.query = query.trimmingCharacters(in: .whitespaces).lowercased()
        }
    }

    /// Does `entry` survive `filter`? The text query tests against the
    /// prebuilt `haystack` (passed in so the view can cache it per revision —
    /// the assistant activity list's own discipline: never re-decode per
    /// keystroke).
    static func matches(_ entry: WorkflowActivityLog.Entry, filter: Filter,
                        haystack: String) -> Bool {
        if let id = filter.workflowID, entry.workflowID != id { return false }
        if filter.problemsOnly, !hasProblems(entry) { return false }
        if !filter.query.isEmpty, !haystack.contains(filter.query) { return false }
        return true
    }

    /// "Problems" = anything Matt would want to audit: a failed action, or an
    /// action that skipped with a reason (all skip receipts carry the word —
    /// "markSpam: skipped — user marked not spam", "llm: daily budget (50)
    /// reached — skipped", "later actions skipped (gate …)").
    static func hasProblems(_ entry: WorkflowActivityLog.Entry) -> Bool {
        !entry.failures.isEmpty
            || entry.actions.contains { $0.localizedCaseInsensitiveContains("skipped") }
    }

    /// The searchable text of one receipt, lowercased once. Covers subject,
    /// sender, workflow name, and every action/failure line — so "slack" finds
    /// webhook receipts and "budget" finds llm skips.
    static func haystack(_ entry: WorkflowActivityLog.Entry) -> String {
        ([MIMEHeader.decode(entry.subject), MIMEHeader.decode(entry.from),
          entry.workflowName, entry.messageID]
            + entry.actions + entry.failures)
            .joined(separator: "\u{1}").lowercased()
    }

    /// One compact row line for a receipt: the taken actions joined, failures
    /// appended with a ✗ so a bad run reads at a glance. Old/late-failure
    /// receipts with no action lines render honestly as such.
    static func summaryLine(_ entry: WorkflowActivityLog.Entry) -> String {
        let parts = entry.actions + entry.failures.map { "✗ \($0)" }
        return parts.isEmpty ? "no actions ran" : parts.joined(separator: " · ")
    }

    /// The distinct workflows present in the receipts, newest-receipt order —
    /// drives the filter picker. Names come from the receipts themselves, so
    /// a deleted workflow's history stays filterable under its last name.
    static func workflowChoices(_ entries: [WorkflowActivityLog.Entry]) -> [(id: UUID, name: String)] {
        var seen = Set<UUID>()
        var out: [(UUID, String)] = []
        for entry in entries where !seen.contains(entry.workflowID) {
            seen.insert(entry.workflowID)
            out.append((entry.workflowID, entry.workflowName.isEmpty ? "(unnamed)" : entry.workflowName))
        }
        return out
    }
}

import Foundation

/// Pure decisioning seams for the assistant pipeline's correctness guards —
/// the rules that keep the spam-feedback loop closed:
///
///  - a USER decision is inviolable (no automatic verdict may overwrite it),
///  - one classification per MESSAGE, not per file (Gmail keeps 2+ copies),
///  - the persisted verdict store is the durable watermark (notmuch tags die
///    with a maildir re-download).
///
/// All statics here are pure and `nonisolated` so they're testable without an
/// AppState harness (see AssistantGuardTests).
extension AppState {

    // MARK: - User decisions are inviolable (notmuch side)

    /// Selector for an `llm-*` tag write. An AUTOMATIC verdict must never
    /// overwrite a user decision, so it carries `and not tag:llm-user` — the
    /// write silently no-ops on any message the user has ruled on. A USER
    /// decision writes unconditionally (it IS the ground truth being recorded).
    nonisolated static func llmTagSelector(messageID mid: String, userDecided: Bool) -> String {
        let base = NotmuchClient.idTerm(mid)
        return userDecided ? base : "\(base) and not tag:llm-user"
    }

    // MARK: - Drafts + own mail stay out of the assistant (ruled)

    /// Query-suffix exclusion for every assistant pass: no classification, no
    /// spam processing, no summaries for DRAFTS (`tag:draft` + the accounts'
    /// Drafts folders — a re-saved draft is new files for the same logical
    /// message, and the model once "summarized" a half-written apology), and
    /// none for the user's OWN mail (handed his own question, a small model
    /// answers it with invented facts instead of summarizing it).
    nonisolated static func assistantExclusionClause(ownAddresses: [String],
                                                     draftsPaths: [String]) -> String {
        var clause = ""
        let own = ownAddresses.filter { !$0.isEmpty }
        if !own.isEmpty {
            clause += " and not (\(own.map { "from:\($0)" }.joined(separator: " or ")))"
        }
        clause += " and not tag:draft"
        if !draftsPaths.isEmpty {
            clause += " and not (\(draftsPaths.map { "folder:\"\($0)\"" }.joined(separator: " or ")))"
        }
        return clause
    }

    /// Per-message form of the same rule, for the paths that don't go through a
    /// notmuch query (the reader's Summarize, the expand backfill): drafts and
    /// the user's own mail are excluded from assistant processing.
    nonisolated static func assistantExcluded(isDraft: Bool, senderAddress: String?,
                                              ownAddresses: Set<String>) -> Bool {
        if isDraft { return true }
        guard let sender = senderAddress?.lowercased(), !sender.isEmpty else { return false }
        return ownAddresses.contains(sender)
    }
}

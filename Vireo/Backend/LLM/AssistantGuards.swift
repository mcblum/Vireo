import Foundation

/// Pure decisioning seams for the assistant pipeline's correctness guards —
/// the rules that keep the spam-feedback loop closed:
///
///  - a USER decision is inviolable (no automatic verdict may overwrite it),
///  - a user's not-spam decision outranks a workflow `markSpam` (RULED
///    2026-07-12 — the workflow-side half of the same inviolability),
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

    // MARK: - User decision outranks a workflow markSpam (RULED 2026-07-12)

    /// True when the user has explicitly marked this message NOT spam — the
    /// decision a workflow `markSpam` action must honor (skip + receipt, no
    /// bogofilter training). Checks BOTH truths deliberately: `entry` is the
    /// durable llm-verdicts.json record, `hasUserHamTag` the live notmuch
    /// `llm-user`+`llm-ham` pair — a maildir tag wipe must not reopen the
    /// hole, and a lost verdict store shouldn't either. Either one blocks.
    /// A user SPAM decision never blocks (the workflow's markSpam is merely
    /// redundant), and the assistant's own ham verdict is not a user decision.
    nonisolated static func userMarkedNotSpam(entry: LLMActivity?, hasUserHamTag: Bool) -> Bool {
        if hasUserHamTag { return true }
        guard let entry, entry.userDecided == true else { return false }
        return entry.verdict == "ham"
    }

    /// The notmuch-side probe for `userMarkedNotSpam`: matches iff the message
    /// carries the user's own not-spam decision (`llm-user` marks the decision
    /// as the USER's; `llm-ham` is its direction).
    nonisolated static func userNotSpamTagSelector(messageID mid: String) -> String {
        "\(NotmuchClient.idTerm(mid)) and tag:llm-user and tag:llm-ham"
    }

    /// The workflow-activity receipt a guard-skipped `markSpam` leaves.
    nonisolated static let workflowMarkSpamSkippedReceipt = "markSpam: skipped — user marked not spam"

    // MARK: - One classification per MESSAGE, not per file

    /// Pair canonical message-ids with their single backing file, preserving the
    /// ids' (newest-first) order. `notmuch --output=files` returns EVERY file of
    /// every match — Gmail keeps 2+ copies (INBOX + All Mail) and a re-saved
    /// draft is a new file per autosave — so iterating files classified the same
    /// logical message repeatedly, and a nondeterministic model then flipped its
    /// own verdict on the second call. One id → one file → one review.
    nonisolated static func orderedPairs(ids: [String],
                                         pairs: [(id: String, file: String)]) -> [(id: String, file: String)] {
        let byID = Dictionary(pairs.map { ($0.id, $0.file) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { id in byID[id].map { (id: id, file: $0) } }
    }

    // MARK: - The persisted verdict store is the durable watermark

    /// The verdict to re-apply as tags WITHOUT a model call, or nil = genuinely
    /// needs review. Reviewed state lives as notmuch tags, and a maildir
    /// re-download erases them — but llm-verdicts.json survives. A message whose
    /// id already has a real persisted verdict is never re-classified (a user
    /// retry goes through retryAssistant, not this gate). "error" and
    /// summary-only entries don't count as reviewed.
    nonisolated static func persistedVerdict(_ entry: LLMActivity?) -> Bool? {
        switch entry?.verdict {
        case "spam":           return true
        case "ham", "trusted": return false
        default:               return nil
        }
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

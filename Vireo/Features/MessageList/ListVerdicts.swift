import Foundation

/// The message list's per-row badge map: each row's live assistant state or
/// settled verdict, plus its preview line (#18 — extracted from
/// `MessageListView.rebuildVerdicts`).
///
/// Two costs this shape removes from every list commit on the main thread
/// (measured ~24 ms per reload at 2,000 rows, Debug, before the extraction):
/// the view-level inputs (`bodyPreferred`, the badge/flock toggles) are read
/// ONCE per pass instead of per row — `bodyPreviewMode` was a defaults lookup,
/// paid twice for each of 2,000 rows — and `reusing` lets a reload that only
/// brought in a few rows build badges for those rows alone.
@MainActor
struct ListVerdicts {
    let activity: LLMActivityLog
    let snippets: SnippetStore
    /// The sender address is on the live allowlist (`SenderRules`).
    let isTrustedSender: (String) -> Bool
    let previewChars: Int
    let bodyPreferred: Bool
    let badgesHidden: Bool
    let flocksEnabled: Bool

    /// Badges for `rows` (keyed by row id, the top message id) and `children`
    /// (expanded threads' sub-messages, keyed by their own message id).
    ///
    /// `reusing`: a map built from the SAME assistant/snippet/preference inputs.
    /// Ids it already holds are copied instead of rebuilt — valid because every
    /// one of those inputs has its own full rebuild trigger in the list (activity
    /// revision, snippet revision, sender rules, the Appearance prefs), so a map
    /// only goes stale through them, never through the row set changing.
    func build(rows: [ThreadSummary], children: [ParsedMessage],
               reusing previous: [String: AssistantBadge]? = nil) -> [String: AssistantBadge] {
        var out: [String: AssistantBadge] = [:]
        out.reserveCapacity(rows.count + children.count)
        var wanted: [String] = []
        func add(_ mid: String) {
            guard out[mid] == nil else { return }
            if let kept = previous?[mid] { out[mid] = kept; return }
            if needsSnippet(mid) { wanted.append(mid) }
            out[mid] = badge(forMessage: mid)
        }
        for thread in rows { add(thread.topMessageID) }
        // Sub-messages of expanded threads badge/summarize like top-level rows —
        // same dict, keyed by their own message id (bounded: only open threads).
        for m in children { add(m.id) }
        // Snippets: fetch-once, stored forever (SnippetStore). Ask for whatever
        // the rebuilt rows are missing — in summary mode that's only the
        // un-summarized rows, which on a real mailbox is still most of them. The
        // store debounces, batches, and bumps its revision when they land (the
        // list observes it); the ask is bounded by the list cap, not the mailbox.
        // No "assistant unconfigured" early-out: snippets need no assistant and
        // back EVERY mode — that guard is what once left summary-mode rows blank
        // until their first verdict landed.
        snippets.request(wanted)
        return out
    }

    private func needsSnippet(_ mid: String) -> Bool {
        ListPreviewResolver.needsSnippet(summary: activity.byMessage[mid]?.summary,
                                         bodyPreferred: bodyPreferred)
    }

    /// One row's badge. The precedence lives in `AssistantBadge.forRow` (pure,
    /// tested); this only gathers the inputs.
    private func badge(forMessage mid: String) -> AssistantBadge? {
        let entry = activity.byMessage[mid]
        let snippet = snippets.snippet(for: mid).map { String($0.prefix(previewChars)) }
        let line = ListPreviewResolver.line(summary: entry?.summary ?? "", snippet: snippet,
                                            bodyPreferred: bodyPreferred)
        return AssistantBadge.forRow(
            entry: entry,
            isTrusted: entry.flatMap { MailSender.extractAddress($0.from) }.map(isTrustedSender) ?? false,
            line: line,
            isQueued: activity.queued.contains(mid),
            // A summary call in flight counts as working too — same state to the
            // user, and it's what the reader's own spinner already keys off.
            isWorking: activity.processing.contains(mid) || activity.summarizing.contains(mid),
            badgesHidden: badgesHidden,
            flocksEnabled: flocksEnabled)
    }
}

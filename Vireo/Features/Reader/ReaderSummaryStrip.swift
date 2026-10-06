import SwiftUI

/// The AI summary strip under the metadata box (#29 split out of
/// `ReaderView`). Observes the LLM activity log ITSELF — summaries and the
/// "Summarizing…" spinner live there — so an activity publish re-renders this
/// strip, not the whole reader. The Appearance toggle is read here too
/// (`@AppStorage`, same key), so the reader body no longer depends on it.
/// The per-message expand set stays the reader's session state (a binding):
/// it must outlive this strip when the selection clears.
struct ReaderSummaryStrip: View {
    @ObservedObject var activity: LLMActivityLog
    /// Settings ▸ Appearance ▸ "Summary in message view" (`ReaderView.showSummaryInReaderKey`).
    @AppStorage(ReaderView.showSummaryInReaderKey) private var showSummaryInReader = true
    /// The LOADED thread (`ReaderView.loadedID`) — see the doc on that state.
    let loadedID: String?
    let messages: [ParsedMessage]
    /// `ReaderView.activeMessage`'s subject — the fallback when the loaded id
    /// isn't one of `messages`.
    let activeSubject: String?
    /// `state.llm.isConfigured && state.llm.summaries`.
    let summariesConfigured: Bool
    @Binding var expandedSummaryIDs: Set<String>
    let onResummarize: (String) -> Void

    var body: some View {
        summaryStrip()
    }

    private var summaryStripVisible: Bool {
        ReaderView.showsSummaryStrip(userEnabled: showSummaryInReader,
                                     summariesConfigured: summariesConfigured,
                                     hasLoadedThread: loadedID != nil,
                                     suspectedSpam: ReaderView.holdsUndecidedSuspect(messages, byMessage: activity.byMessage))
    }

    @ViewBuilder private func summaryStrip() -> some View {
        if summaryStripVisible, let id = loadedID {
            let summary = activity.byMessage[id]?.summary
            let working = activity.summarizing.contains(id)
            let trimmedSummary = summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasSummary = !(trimmedSummary?.isEmpty ?? true)
            let headline = trimmedSummary.map(ReaderView.summaryHeadline)
            // Only a MULTI-sentence summary has anything to disclose — a
            // one-liner already IS its own headline, so no chevron for it.
            let hasMore = hasSummary && headline != trimmedSummary
            let expanded = hasMore && expandedSummaryIDs.contains(id)
            // 0.0.76 — design review: "API performance report for Tuesday,
            // September 15 2026" largely repeated a subject that already said
            // as much. SummaryRelevance is the pure rule; when the headline
            // adds nothing beyond the subject, the row below drops it in
            // favor of a tiny "Summary" label + chevron only — never a muted
            // sentence explaining that there's nothing to say (still a whole
            // line to read).
            let subject = messages.first(where: { $0.id == id })?.subject ?? activeSubject ?? ""
            let isRedundant = hasSummary && (headline.map {
                SummaryRelevance.isRedundant(headline: $0, subject: subject)
            } ?? false)
            VStack(alignment: .leading, spacing: expanded ? 4 : 0) {
                // CONSTANT height, whatever the content: a wrapping summary
                // used to make the strip taller than "No summary yet", so
                // every selection change shoved the message body up/down in
                // sync with the click (0.0.76: completed summaries now
                // collapse to their headline — first sentence — one line,
                // with a chevron to disclose the rest on demand instead of
                // the strip always paying for its tallest possible content).
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.caption)
                        .foregroundStyle(Theme.accent)
                    if hasSummary, isRedundant {
                        // Minimal form: the summary doesn't say anything the
                        // subject didn't already say, so no headline text —
                        // just a tiny caption label, one caption-height line.
                        // The chevron (when there IS more than one sentence)
                        // still discloses the full text on demand; nothing
                        // stored or deleted, just de-emphasized.
                        Text("Summary")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        if hasMore {
                            HoverIconButton(size: CGSize(width: 18, height: 18), action: {
                                if expanded { expandedSummaryIDs.remove(id) } else { expandedSummaryIDs.insert(id) }
                            }) {
                                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Color.secondary)
                            }
                            .help(expanded ? "Show less" : "Show full summary")
                            .accessibilityLabel(expanded ? "Collapse summary" : "Expand summary")
                        }
                    } else if hasSummary, let headline {
                        Text(headline)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .textSelection(.enabled)
                            .help(trimmedSummary ?? "")
                        if hasMore {
                            HoverIconButton(size: CGSize(width: 18, height: 18), action: {
                                if expanded { expandedSummaryIDs.remove(id) } else { expandedSummaryIDs.insert(id) }
                            }) {
                                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Color.secondary)
                            }
                            .help(expanded ? "Show less" : "Show full summary")
                            .accessibilityLabel(expanded ? "Collapse summary" : "Expand summary")
                        }
                    } else {
                        Text(working ? "Summarizing…" : "No summary yet")
                            .font(.callout).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 8)
                    if working {
                        ProgressView().controlSize(.small)
                    } else {
                        HoverIconButton(size: CGSize(width: 22, height: 22), action: { onResummarize(id) }) {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                        }
                        .help(summary == nil ? "Summarize this conversation" : "Re-summarize")
                    }
                }
                .frame(height: 24)
                // The full summary, wrapped, only while expanded — the strip
                // costs one extra line only for a summary someone actually asked
                // to see in full.
                if expanded, let trimmedSummary {
                    Text(trimmedSummary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, Theme.gutter).padding(.vertical, 4)
            .background(Theme.accent.opacity(0.05))
        }
    }
}

/// The summarize-on-answer trigger (`ReaderView.summarizeOnAnswer`), hung
/// in the metadata box's background. It observes the activity log so the
/// Spam?/Not spam gate is re-read when a verdict resolves — the reader body
/// itself no longer observes the log (#29). Same `.onChange` the box used to
/// carry; `Color.clear` gives it a mounted node for exactly as long as the box.
struct ReaderSuspectGateWatcher: View {
    @ObservedObject var activity: LLMActivityLog
    let messages: [ParsedMessage]
    let onChange: (_ wasHeld: Bool, _ isHeld: Bool) -> Void

    var body: some View {
        Color.clear
            .onChange(of: ReaderView.holdsUndecidedSuspect(messages, byMessage: activity.byMessage)) {
                onChange($0, $1)
            }
    }
}

extension ReaderView {
    /// Whether the summary strip renders — the user's Appearance toggle gates
    /// it on top of the assistant preconditions. Pure pin for tests
    /// (ReaderSummaryStripTests); the view reads it via `summaryStripVisible`.
    nonisolated static func showsSummaryStrip(userEnabled: Bool,
                                              summariesConfigured: Bool,
                                              hasLoadedThread: Bool,
                                              suspectedSpam: Bool) -> Bool {
        userEnabled && summariesConfigured && hasLoadedThread && !suspectedSpam
    }

    /// The one-line headline a COMPLETED summary collapses to (0.0.76 —
    /// design review: the strip stayed a permanent full sentence, pushing
    /// reading down the page) — the summary's first sentence, or the whole
    /// trimmed string when it has none (the view's own `lineLimit(1)`
    /// truncates a still-too-long headline visually; this only prefers a
    /// clean sentence break over an arbitrary mid-word cut). PURE — pin for
    /// `ReaderSummaryStripTests`.
    nonisolated static func summaryHeadline(_ summary: String) -> String {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: #"[.!?](\s|$)"#, options: .regularExpression) else {
            return trimmed
        }
        return String(trimmed[..<trimmed.index(after: range.lowerBound)])
    }

    /// An undecided suspect anywhere in the loaded thread suppresses ALL
    /// summarization UI and triggers: the 0.0.63 posture is that nothing is
    /// summarized until the user answers the Spam?/Not Spam question — so no
    /// strip, no "Summarizing…", no summarize-on-view. Clears the moment the
    /// tag does (Not Spam removes `suspected-spam`; Mark as Spam files it).
    ///
    /// 0.0.76: the ASSISTANT's own unanswered "Review" verdict (`verdict ==
    /// "spam"`, not applied, not resolved — exactly what `assistantBanner`
    /// shows Mark as Spam / Not spam for) counts the same way. Matt saw the
    /// spam question and a "Summarizing…" bar stacked on one message; the
    /// question comes first, and answering Not spam resolves the entry so the
    /// summary strip takes the banner's place.
    static func holdsUndecidedSuspect(_ messages: [ParsedMessage],
                                      byMessage: [String: LLMActivity]) -> Bool {
        messages.contains { m in
            if m.tags.contains("suspected-spam") { return true }
            if let v = byMessage[m.id], v.verdict == "spam", v.applied != true, v.resolved != true {
                return true
            }
            return false
        }
    }
}

import SwiftUI

/// The heuristic suspected-spam banner (#29 split out of `ReaderView`).
/// Observes the LLM activity log itself (it hides while the assistant's own
/// question is up), so verdict churn re-renders the banner, not the reader.
/// `state` is for the actions only; the session sets are the reader's,
/// passed as bindings so they outlive a selection change.
struct ReaderSuspectedSpamBanner: View {
    @ObservedObject var activity: LLMActivityLog
    let state: AppState
    let message: ParsedMessage
    @Binding var answeredSuspects: Set<String>
    @Binding var expandedWarningIDs: Set<String>
    /// `ReaderView.advancePastCurrent` — filed to spam → flow to the next.
    let onAdvance: () -> Void

    var body: some View {
        suspectedSpamBanner(message)
    }

    /// The deterministic twin of `assistantBanner`: a heuristic spam layer
    /// (rules/bogofilter) suspects this message. Heuristics mark, never file
    /// (the 0.0.63 posture — SpamPipeline.classificationTagPlan), so the mail
    /// sits in the inbox with this banner asking the user to answer. Hidden
    /// while the assistant's own spam banner is up — one question at a time.
    @ViewBuilder private func suspectedSpamBanner(_ m: ParsedMessage) -> some View {
        let assistantAsking = activity.byMessage[m.id].map {
            $0.verdict == "spam" && $0.applied != true && $0.resolved != true
        } ?? false
        if m.tags.contains("suspected-spam"), !answeredSuspects.contains(m.id), !assistantAsking {
            let expanded = expandedWarningIDs.contains(m.id)
            let serverFlagged = m.tags.contains(ReplyRescue.serverSpamTag)
            HStack(spacing: 10) {
                Image(systemName: "questionmark.diamond").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(SuspectedSpamWording.bannerTitle(serverFlagged: serverFlagged))
                            .font(.callout.weight(.medium)).lineLimit(1)
                        HoverLinkText(text: expanded ? "Hide" : "Details", font: .caption2, tint: .secondary) {
                            if expanded { expandedWarningIDs.remove(m.id) } else { expandedWarningIDs.insert(m.id) }
                        }
                    }
                    if expanded {
                        Text(SuspectedSpamWording.bannerDetail(serverFlagged: serverFlagged))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                TextPillButton(title: "Mark as Spam", tint: .orange, filled: true) {
                    answeredSuspects.insert(m.id)
                    state.markSpam(messageID: m.id)
                    onAdvance()   // filed to spam → flow to the next message
                }
                // "Not Spam" clears the flag and vouches for the sender — the
                // message stays right here, so don't advance.
                TextPillButton(title: "Not Spam", tint: .secondary) {
                    answeredSuspects.insert(m.id)
                    state.markNotSpam(messageID: m.id)
                }
            }
            .padding(.horizontal, Theme.gutter).padding(.vertical, 8)
            .background(Color.orange.opacity(0.10))
        }
    }
}

/// The assistant's unanswered spam verdict on the open message (#29 split
/// out of `ReaderView`) — observes the LLM activity log itself, like
/// `ReaderSuspectedSpamBanner`. `state` is for the actions only.
struct ReaderAssistantBanner: View {
    @ObservedObject var activity: LLMActivityLog
    let state: AppState
    let message: ParsedMessage
    @Binding var expandedWarningIDs: Set<String>
    /// `ReaderView.advancePastCurrent` — filed to spam → flow to the next.
    let onAdvance: () -> Void

    var body: some View {
        assistantBanner(message)
    }

    @ViewBuilder private func assistantBanner(_ m: ParsedMessage) -> some View {
        if let v = activity.byMessage[m.id], v.verdict == "spam", v.applied != true, v.resolved != true {
            // Evidence-first wording (0.0.76): "Assistant flagged this as spam" read as a
            // conclusion the reason line then undercut with hedged, mismatch-shaped
            // language. VerdictWording is the one place list/reader/assistant agree on
            // how to phrase a verdict — see its header comment. The banner is one line
            // by default; the evidence sits behind a Details disclosure so the stack
            // above the message stays short.
            let vk = VerdictKind.from(verdict: v.verdict, applied: v.applied, trusted: false)
            let rawFrom = m.from.name.map { "\($0) <\(m.from.address)>" } ?? m.from.address
            let evidence = VerdictWording.evidence(for: vk, from: rawFrom, reason: v.reason)
            let hasEvidence = !(evidence?.isEmpty ?? true)
            let expanded = hasEvidence && expandedWarningIDs.contains(m.id)
            HStack(spacing: 10) {
                Image(systemName: "sparkles").foregroundStyle(.yellow)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(VerdictWording.title(for: vk, from: rawFrom, reason: v.reason))
                            .font(.callout.weight(.medium)).lineLimit(1)
                        if hasEvidence {
                            HoverLinkText(text: expanded ? "Hide" : "Details", font: .caption2, tint: .secondary) {
                                if expanded { expandedWarningIDs.remove(m.id) } else { expandedWarningIDs.insert(m.id) }
                            }
                        }
                    }
                    if expanded, let evidence {
                        Text(evidence).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                TextPillButton(title: "Mark as Spam", tint: .orange, filled: true) {
                    state.approveFlagged(v)
                    onAdvance()   // filed to spam → flow to the next message
                }
                // "Not spam" rescues it — the message stays in the inbox, so don't advance.
                TextPillButton(title: "Not spam", tint: .secondary) { state.rejectFlagged(v, reason: "") }
                // Pop-out: the assistant panel's per-message detail — the model's
                // reason, confidence, and raw response for THIS message.
                HoverIconButton(size: CGSize(width: 26, height: 22), action: {
                    state.requestedAssistantPane = .messageDetail(m.id)
                    state.showAssistantDrawer = true
                }) {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .help("Show details in the assistant panel")
            }
            .padding(.horizontal, Theme.gutter).padding(.vertical, 8)
            .background(Color.yellow.opacity(0.10))
        }
    }
}

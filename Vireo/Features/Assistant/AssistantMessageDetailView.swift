import SwiftUI

/// Which action chips the per-message detail view offers for a verdict — the same
/// chip set the activity feed's rows use, extracted as a pure oracle so the
/// mapping is unit-testable (see AssistantMessageDetailTests).
enum AssistantDetailAction: Equatable {
    case markSpam, notSpam, retry, rescan
}

extension VerdictKind {
    /// Action chips for this verdict. An `outcome` (the message was deleted /
    /// archived / moved outside the assistant) supersedes everything — a message
    /// that's already been handled elsewhere offers nothing.
    func detailActions(outcome: String?) -> [AssistantDetailAction] {
        guard outcome == nil else { return [] }
        switch self {
        case .trusted, .summary: return []
        case .ok:        return [.markSpam]
        case .wouldFlag: return [.markSpam, .notSpam]
        case .spam:      return [.notSpam]
        case .abstain:   return [.markSpam, .rescan]
        case .error:     return [.retry]
        }
    }
}

/// The assistant panel's "This message" scope: everything the assistant recorded
/// about ONE message — verdict, reason, summary, and the raw model response —
/// instead of a feed. This is the normal-user face of the panel; the decisions
/// feed lives one segment over (see AssistantPanel.ActivityScope).
struct AssistantMessageDetailView: View {
    let entry: LLMActivity?
    /// Whether a message is selected at all — distinguishes "select something"
    /// from "selected, but the assistant hasn't reviewed it".
    let hasSelection: Bool
    var isTrusted = false
    var isRetrying = false
    var onApprove: (LLMActivity) -> Void = { _ in }
    var onReject: (LLMActivity, String) -> Void = { _, _ in }
    var onUnspam: (LLMActivity) -> Void = { _ in }
    var onRetry: (LLMActivity) -> Void = { _ in }

    @State private var rejecting = false
    @State private var reason = ""

    var body: some View {
        if let entry {
            ScrollView {
                detail(entry)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
        } else if hasSelection {
            ContentUnavailableView("Not reviewed yet", systemImage: "sparkles",
                description: Text("The assistant hasn’t reviewed this message. Incoming mail is reviewed as it arrives."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("No message selected", systemImage: "sparkles",
                description: Text("Select a message to see what the assistant thought of it."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func detail(_ entry: LLMActivity) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            // Verdict line: badge (spelled out — this is the "explain it fully"
            // surface, so `.trusted`/`.ok` get their long form instead of the
            // list's bare "Trusted"/"OK") + confidence. The badge's tooltip
            // carries what produced it — no separate redundant label needed
            // (a prior pass showed BOTH the "Trusted" pill and a second
            // "Trusted sender" label here, saying the same thing twice).
            HStack(spacing: 8) {
                badge(entry)
                if let c = entry.confidence {
                    Text("\(Int((c * 100).rounded()))% confident")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.subject.isEmpty ? "(no subject)" : MIMEHeader.decode(entry.subject))
                    .font(.subheadline.weight(.medium))
                    .strikethrough(entry.outcome != nil, color: .secondary)
                    .textSelection(.enabled)
                Text(MIMEHeader.decode(entry.from))
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            if let outcome = entry.outcome {
                // Handled outside the assistant — say what happened instead of chips.
                Label(outcome, systemImage: Self.outcomeIcon(outcome))
                    .font(.caption).foregroundStyle(.secondary)
            }

            if let reason = entry.reason, !reason.isEmpty {
                section("Why") {
                    Text(reason).font(.callout).textSelection(.enabled)
                }
            }

            if let summary = entry.summary, !summary.isEmpty {
                section("Summary") {
                    Text(summary).font(.callout).textSelection(.enabled)
                }
            }

            actionChips(entry)

            section("Model response") {
                Text(entry.responseDisplayText)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                        .fill(Color.secondary.opacity(0.07)))
            }

            // Meta footer: which model, how long it took, when.
            HStack(spacing: 6) {
                Text(entry.model)
                if let ms = entry.latencyMs { Text("· \(ms) ms") }
                Text("· \(entry.date.formatted(date: .abbreviated, time: .shortened))")
            }
            .font(.caption2).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder private func actionChips(_ entry: LLMActivity) -> some View {
        let actions = verdictKind(entry).detailActions(outcome: entry.outcome)
        if !actions.isEmpty {
            HStack(spacing: 8) {
                ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                    chip(action, entry: entry)
                }
            }
            .popover(isPresented: $rejecting) { reasonForm(entry) }
        }
    }

    @ViewBuilder private func chip(_ action: AssistantDetailAction, entry: LLMActivity) -> some View {
        switch action {
        case .markSpam:
            TextPillButton(title: "Mark as Spam", tint: .orange, filled: true) { onApprove(entry) }
        case .notSpam:
            // For an applied move, undo it; for a flag, offer the teach-the-model form.
            TextPillButton(title: "Not Spam", tint: .secondary) {
                if entry.applied == true { onUnspam(entry) } else { reason = ""; rejecting = true }
            }
        case .retry:
            if isRetrying { retryingIndicator } else {
                TextPillButton(title: "Retry", tint: Theme.accent, filled: true) { onRetry(entry) }
            }
        case .rescan:
            if isRetrying { retryingIndicator } else {
                TextPillButton(title: "Rescan", tint: .secondary) { onRetry(entry) }
            }
        }
    }

    private var retryingIndicator: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("Retrying…").font(.caption).foregroundStyle(.secondary)
        }
    }

    /// "You're wrong, and here's why" — optional reason that teaches the model.
    private func reasonForm(_ entry: LLMActivity) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Why isn’t this spam?").font(.subheadline.weight(.semibold))
            TextField("Optional — helps the assistant learn", text: $reason, axis: .vertical)
                .lineLimit(2...4).frame(width: 260)
            HStack {
                Spacer()
                Button("Not spam") { onReject(entry, reason); rejecting = false }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
    }

    private func verdictKind(_ entry: LLMActivity) -> VerdictKind {
        VerdictKind.from(verdict: entry.verdict, applied: entry.applied, trusted: isTrusted)
    }

    /// Spelled-out label ("Trusted sender (on your allowlist)", "Assistant:
    /// looks fine") via `VerdictWording.detailLabel` — this per-message view has
    /// room a dense list row doesn't. The tooltip carries the "why" — what
    /// actually produced the verdict — so the mechanism is always one hover
    /// away even where the label itself stays short (Spam/Error/…).
    private func badge(_ entry: LLMActivity) -> some View {
        let kind = verdictKind(entry)
        let color = kind.badge.color
        return Text(VerdictWording.detailLabel(for: kind))
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.18)))
            .foregroundStyle(color)
            .help(VerdictWording.explanation(for: kind))
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    private static func outcomeIcon(_ outcome: String) -> String {
        switch outcome {
        case "Deleted":  return "trash"
        case "Archived": return "archivebox"
        case "Moved":    return "folder"
        default:         return "checkmark"
        }
    }
}

extension AssistantMessageDetailView {
    /// The entry to show, given the candidate message ids in priority order
    /// (banner pop-out override → collapsed focus → list selection): the first id
    /// that actually has a recorded verdict wins, so a focused message the
    /// assistant never saw doesn't blank the panel when the thread's entry exists.
    /// Pure, so the priority rule is unit-testable.
    nonisolated static func resolveEntry(ids: [String?],
                                         byMessage: [String: LLMActivity]) -> LLMActivity? {
        for case let id? in ids {
            if let entry = byMessage[id] { return entry }
        }
        return nil
    }
}

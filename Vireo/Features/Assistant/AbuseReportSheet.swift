import SwiftUI

/// The review-before-you-accuse sheet (0.0.57).
///
/// Reporting spam to a host is an accusation sent from the user's own address,
/// carrying the whole original message. Two things follow, and the sheet exists
/// for both: the user sees exactly who it goes to *and why* before anything is
/// sent, and unverified recipients — those resting on a `DKIM-Signature` the
/// SENDER wrote — start unchecked, so a forged header can never aim Vireo's
/// complaints at a third party on the spammer's behalf.
///
/// Root-attachment host: parks the sheet on its own clear background node (one
/// sheet-family modifier per node), matching `UnsubscribeBlockedSheetHost`.
struct AbuseReportSheetHost: View {
    @EnvironmentObject private var engine: AbuseReportEngine

    var body: some View {
        Color.clear
            .sheet(item: $engine.pendingReport) { draft in
                AbuseReportSheet(draft: draft, engine: engine) { engine.dismiss() }
            }
            .background {
                // A second node: two sheet-family modifiers on ONE node silently
                // drop all but the last on macOS (the stacked-alert rule).
                Color.clear.alert("Can't report this message",
                                  isPresented: .init(get: { engine.prepareFailure != nil },
                                                     set: { if !$0 { engine.clearFailure() } })) {
                    Button("OK", role: .cancel) { engine.clearFailure() }
                } message: {
                    Text(engine.prepareFailure?.message ?? "")
                }
            }
    }
}

struct AbuseReportSheet: View {
    let draft: AbuseReportEngine.Draft
    let engine: AbuseReportEngine
    let dismiss: () -> Void

    private enum Phase: Equatable {
        case review, sending
        case sent(AbuseReportEngine.SendResult)
    }
    @State private var phase: Phase = .review
    @State private var selected: Set<String> = []
    @State private var includeSpamCop = false
    @State private var showingReport = false
    /// Set once from the draft — re-deriving on every body pass would stomp the
    /// user's own checkbox changes.
    @State private var primed = false

    private var chosen: [SpamForensics.Contact] {
        draft.contacts.filter { selected.contains($0.address) }
    }
    private var canSend: Bool {
        !chosen.isEmpty || (includeSpamCop && draft.spamCopAddress != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            switch phase {
            case .review:  reviewBody
            case .sending: progressLine("Sending…")
            case .sent(let result): resultView(result)
            }
            Divider()
            footer
        }
        .padding(18)
        .frame(width: 560)
        .onAppear {
            guard !primed else { return }
            primed = true
            selected = draft.defaultSelection
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.shield")
                .font(.title2).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Report spam to the sender's host").font(.headline)
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var subtitle: String {
        if let esp = draft.evidence.espName {
            return "This message was sent through \(esp). Their abuse desk can act on it."
        }
        return "These are the operators Vireo could identify from the message's headers."
    }

    // MARK: - Review

    @ViewBuilder private var reviewBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The strongest impersonation signal available without crypto, and
            // it costs nothing — the verdict is already in the headers.
            if draft.evidence.dmarcFailed {
                Label("Your mail server says this message failed DMARC — the From address "
                      + "(\(draft.evidence.fromAddress ?? "unknown")) is probably forged.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.red)
            }

            if !draft.priorReports.isEmpty {
                Label(draft.priorReports.count == 1
                      ? "You've already reported this sender once."
                      : "You've already reported this sender \(draft.priorReports.count) times.",
                      systemImage: "clock.arrow.circlepath")
                    .font(.callout).foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Send to").font(.caption).foregroundStyle(.secondary)
                ForEach(draft.contacts) { contact in
                    contactRow(contact)
                }
                if let spamCop = draft.spamCopAddress {
                    spamCopRow(spamCop)
                }
            }

            disclosure

            HoverRow(onTap: { showingReport.toggle() }) {
                Label(showingReport ? "Hide the report" : "Show the report Vireo will send",
                      systemImage: showingReport ? "chevron.down" : "chevron.right")
                    .font(.callout)
            }

            if showingReport {
                ScrollView {
                    // Previewed against the CURRENT selection, so the To: line is
                    // the truth. With nothing ticked there is no report to show —
                    // rendering one addressed to every candidate would imply
                    // recipients who wouldn't receive it.
                    Text(chosen.isEmpty
                         ? "Choose at least one abuse desk above to see the report."
                         : engine.reportPreview(draft, to: chosen))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(chosen.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(height: 180)
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                    .fill(Color.secondary.opacity(0.08)))
            }
        }
    }

    private func contactRow(_ contact: SpamForensics.Contact) -> some View {
        HoverRow(onTap: { toggle(contact.address) }) {
            HStack(spacing: 10) {
                Image(systemName: selected.contains(contact.address) ? "checkmark.square.fill" : "square")
                    .foregroundStyle(selected.contains(contact.address) ? Theme.accent : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(contact.address).font(Theme.body)
                        trustBadge(contact.trust)
                    }
                    Text(contact.reason).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Verified needs no badge — it's the expected case and the pre-checked box
    /// already says it. Unverified (a provider contact resting on the sender's
    /// own claim) is labeled, and starts unchecked.
    @ViewBuilder private func trustBadge(_ trust: SpamForensics.Trust) -> some View {
        switch trust {
        case .verified:
            EmptyView()
        case .unverified:
            badge("unverified", .orange)
        }
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.18)))
            .foregroundStyle(color)
    }

    private func spamCopRow(_ address: String) -> some View {
        HoverRow(onTap: { includeSpamCop.toggle() }) {
            HStack(spacing: 10) {
                Image(systemName: includeSpamCop ? "checkmark.square.fill" : "square")
                    .foregroundStyle(includeSpamCop ? Theme.accent : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(address).font(Theme.body)
                    Text(draft.spamCopOverBudget
                         ? "SpamCop — over their 50 KB limit, so it may be rejected"
                         : "SpamCop — notifies the source network and feeds the SCBL blocklist")
                        .font(.caption)
                        .foregroundStyle(draft.spamCopOverBudget ? .orange : .secondary)
                }
            }
        }
    }

    /// The plain statement of what leaves the machine. Not fine print — this is
    /// the one thing the user cannot undo after clicking Send.
    private var disclosure: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Sent from \(draft.from.address) through your own mail server.",
                  systemImage: "paperplane")
                .font(.caption).foregroundStyle(.secondary)
            Label(draft.headersOnly
                  ? "The message was too large to attach whole — its full headers go instead."
                  : "The complete original message, including all headers, is attached.",
                  systemImage: "doc.text")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: - Result

    @ViewBuilder private func resultView(_ result: AbuseReportEngine.SendResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if result.succeeded {
                Label(sentSummary(result), systemImage: "checkmark.circle.fill")
                    .font(.callout).foregroundStyle(.green)
            } else {
                Label(result.error ?? "The report couldn't be sent.", systemImage: "xmark.circle")
                    .font(.callout).foregroundStyle(.red)
                if !result.recipients.isEmpty {
                    Text("Delivered to \(result.recipients.joined(separator: ", ")) — the rest did not go.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func sentSummary(_ result: AbuseReportEngine.SendResult) -> String {
        var parts: [String] = []
        if !result.recipients.isEmpty {
            parts.append("Reported to \(result.recipients.joined(separator: ", "))")
        }
        if result.spamCopSent { parts.append("submitted to SpamCop") }
        return parts.isEmpty ? "Sent." : parts.joined(separator: ", ") + "."
    }

    private func progressLine(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
    }

    // MARK: - Footer

    @ViewBuilder private var footer: some View {
        HStack(spacing: 8) {
            Spacer()
            switch phase {
            case .review:
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Send Report") { send() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    .disabled(!canSend)
            case .sending:
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            case .sent:
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
            }
        }
    }

    // MARK: - Actions

    private func toggle(_ address: String) {
        if selected.contains(address) { selected.remove(address) } else { selected.insert(address) }
    }

    private func send() {
        phase = .sending
        Task {
            let result = await engine.send(draft, to: chosen, alsoSpamCop: includeSpamCop)
            phase = .sent(result)
        }
    }
}

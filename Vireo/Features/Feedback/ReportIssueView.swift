import SwiftUI
import AppKit

/// Help ▸ Report an Issue… — an in-app form that sends a user-written report to
/// Vireo's own GlitchTip instance (see `IssueReporter`). Works regardless of the
/// Settings ▸ Diagnostics opt-in: pressing Send is itself the explicit ask for
/// this one payload to leave the Mac. The form asks separately — with the exact
/// values shown — whether anonymous diagnostic info may ride along, and offers
/// plain email as the fallback for builds without a reporting server.
struct ReportIssueView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var report = IssueReport()
    @State private var phase: Phase = .editing

    private enum Phase: Equatable {
        case editing, sending, sent
        case failed(String)
    }

    private var trimmedDescription: String {
        report.description.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var trimmedEmail: String {
        report.email.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var canSend: Bool {
        !trimmedDescription.isEmpty
            && (trimmedEmail.isEmpty || trimmedEmail.contains("@"))
            && phase != .sending
    }

    /// The exact facts the consent switch would attach, shown to the user
    /// verbatim so they consent to specifics, not to a category.
    private var diagnosticsLine: String {
        let d = IssueReporter.currentDiagnostics()
        return "Vireo \(d.appVersion) (\(d.build)) · macOS \(d.osVersion) · \(d.macModel)"
    }

    var body: some View {
        Group {
            if phase == .sent { sentView } else { formView }
        }
        .padding(Theme.gutter * 1.5)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: form

    private var formView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Found a bug or something confusing? Describe it below — it goes straight to Vireo's own server, never a third party.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                Text("What happened?").foregroundStyle(.secondary)
                IssueDescriptionEditor(text: $report.description)
                Text("Include what you did, what you expected, and what you saw instead.")
                    .font(.caption).foregroundStyle(.tertiary)
            }

            LabeledField(label: "Email", text: $report.email,
                         placeholder: "optional",
                         help: "Only used to reply about this report. Leave blank to send anonymously.")

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Toggle("Include anonymous diagnostic info", isOn: $report.includeDiagnostics)
                Text("Attaches exactly this: \(diagnosticsLine). It helps reproduce the problem and identifies your Mac's hardware model, not you.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("**Never included:** your messages, addresses, subjects, account names, or passwords.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if case .failed(let message) = phase {
                Text("Couldn't send: \(message)")
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !IssueReporter.isConfigured {
                Text("This build has no reporting server configured — use “Email Instead” below.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                // Always-available escape hatch; the only path in dev builds/forks,
                // and the recovery path when the server can't be reached.
                if !IssueReporter.isConfigured || isFailed {
                    Button("Email Instead") { openMailFallback() }
                        .buttonStyle(.link)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button(phase == .sending ? "Sending…" : "Send Report") { send() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSend || !IssueReporter.isConfigured)
            }
        }
    }

    private var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    // MARK: sent

    private var sentView: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 36)).foregroundStyle(Theme.accent)
            Text("Thanks — your report is on its way.")
                .font(Theme.body)
            Text(trimmedEmail.isEmpty
                 ? "It was sent anonymously."
                 : "If a reply is needed, it'll go to \(trimmedEmail).")
                .font(.caption).foregroundStyle(.secondary)
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }

    // MARK: actions

    private func send() {
        var outgoing = report
        outgoing.description = trimmedDescription
        phase = .sending
        Task {
            do {
                try await IssueReporter.send(outgoing)
                phase = .sent
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    /// mailto: fallback, pre-filled with whatever was typed so nothing is lost.
    private func openMailFallback() {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "matt@mattblum.com"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "Vireo Feedback"),
            URLQueryItem(name: "body", value: trimmedDescription),
        ]
        if let url = components.url { NSWorkspace.shared.open(url) }
    }
}

/// Multiline sibling of `LabeledField` for feedback bodies (issue reports and
/// crash feedback): same box treatment (secondary fill deepening on focus,
/// accent border, `Theme.controlRadius`), label above instead of beside because
/// the input is a paragraph, not a value.
struct IssueDescriptionEditor: View {
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        TextEditor(text: $text)
            .font(Theme.body)
            .scrollContentBackground(.hidden)
            .focused($focused)
            .padding(6)
            .frame(minHeight: 110)
            .background(
                RoundedRectangle(cornerRadius: Theme.controlRadius)
                    .fill(Color.secondary.opacity(focused ? 0.20 : 0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.controlRadius)
                    .strokeBorder(focused ? Theme.accent : .clear, lineWidth: 1)
            )
    }
}

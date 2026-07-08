import SwiftUI

/// Shown (via RootView's launch prompt) on the first launch after a crash, for
/// users who have crash reporting on: the technical report already went out
/// automatically, and this attaches their own account of what they were doing
/// to that same crash event — GlitchTip surfaces it on the issue's "User
/// Reports" tab, right next to the stack trace it explains.
struct CrashFeedbackView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var feedback = IssueReporter.CrashFeedback(
        eventID: Telemetry.crashedLastRunEventID ?? "")
    @State private var phase: Phase = .editing

    private enum Phase: Equatable {
        case editing, sending, sent
        case failed(String)
    }

    private var trimmedComments: String {
        feedback.comments.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var trimmedEmail: String {
        feedback.email.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var canSend: Bool {
        !trimmedComments.isEmpty && !feedback.eventID.isEmpty
            && (trimmedEmail.isEmpty || trimmedEmail.contains("@"))
            && phase != .sending
    }

    var body: some View {
        Group {
            if phase == .sent { sentView } else { formView }
        }
        .padding(Theme.gutter * 1.5)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var formView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("The technical crash report was already sent (you have crash reporting on). What people were doing right before a crash is often the missing clue — if you have a moment, describe it and your note gets attached to that exact report.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                Text("What were you doing when it crashed?").foregroundStyle(.secondary)
                IssueDescriptionEditor(text: $feedback.comments)
            }

            LabeledField(label: "Email", text: $feedback.email,
                         placeholder: "optional",
                         help: "Only used to reply about this crash. Leave blank to stay anonymous.")

            Text("Only this note and the optional email are sent — nothing else is added to the report.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if case .failed(let message) = phase {
                Text("Couldn't send: \(message)")
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("No Thanks") { dismiss() }
                Button(phase == .sending ? "Sending…" : "Send Note") { send() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSend)
            }
        }
    }

    private var sentView: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 36)).foregroundStyle(Theme.accent)
            Text("Thanks — your note is attached to the crash report.")
                .font(Theme.body)
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }

    private func send() {
        var outgoing = feedback
        outgoing.comments = trimmedComments
        phase = .sending
        Task {
            do {
                try await IssueReporter.sendCrashFeedback(outgoing)
                phase = .sent
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}

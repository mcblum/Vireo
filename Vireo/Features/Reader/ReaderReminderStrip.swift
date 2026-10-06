import SwiftUI

/// The pending-"Remind Me" band (#29 split out of `ReaderView`). Observes
/// `ReminderStore` directly, so a reminder set/changed/cancelled re-renders
/// this band alone — this replaces the reader body's
/// `.onReceive(state.reminders.objectWillChange)` + `remindersTick` re-render
/// hack (one fewer modifier on the reader's type-checker-limited root chain).
/// `state` is for the actions only; nothing here reads it to render.
struct ReaderReminderStrip: View {
    @ObservedObject var reminders: ReminderStore
    let state: AppState
    /// The LOADED thread (`ReaderView.loadedID`).
    let loadedID: String?

    var body: some View {
        reminderStrip()
    }

    /// Pending "Remind Me" on the loaded conversation — an accent-tinted band
    /// under the summary strip: the bell, when it fires (ReminderPhrase), and a
    /// trailing menu to move or cancel it. Same constant-height treatment as the
    /// summary strip so selection changes never shove the body around.
    /// Observed above (`reminders`), so a ReminderStore change re-renders it.
    @ViewBuilder private func reminderStrip() -> some View {
        if let id = loadedID,
           let pending = reminders.pending(forMessageID: id),
           pending.kind == .reminder {
            HStack(spacing: 8) {
                Image(systemName: "bell.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.accent)
                Text(ReminderPhrase.text(fire: pending.fireDate))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                // Same icon treatment as the summary strip's refresh above.
                TriageMenu(systemName: "ellipsis",
                           help: "Change or cancel this reminder",
                           side: 22, iconFont: .caption2) {
                    Section("Change to") {
                        SnoozeMenuItems { date in
                            rescheduleReminder(pending, to: date)
                        } custom: {
                            state.customSnoozeRequest = CustomSnoozeRequest(kind: .reminder) { [weak state] date in
                                guard let state else { return }
                                if let live = state.reminders.pending(forMessageID: pending.messageID) {
                                    state.cancelReminder(live)
                                }
                                state.remindThread(messageID: pending.messageID, at: date,
                                                   subject: pending.subject, sender: pending.sender)
                            }
                        }
                    }
                    Divider()
                    Button("Cancel Reminder", role: .destructive) {
                        state.cancelReminder(pending)
                    }
                }
            }
            .frame(height: 24)
            .padding(.horizontal, Theme.gutter).padding(.vertical, 4)
            .background(Theme.accent.opacity(0.12))
        }
    }

    /// Swap a reminder's fire time: cancel + recreate with the same message.
    private func rescheduleReminder(_ pending: MailReminder, to date: Date) {
        if let live = state.reminders.pending(forMessageID: pending.messageID) {
            state.cancelReminder(live)
        }
        state.remindThread(messageID: pending.messageID, at: date,
                           subject: pending.subject, sender: pending.sender)
    }
}

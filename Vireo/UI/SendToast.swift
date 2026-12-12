import SwiftUI

/// "Message … sent!" capsule for a held outgoing message (see PendingSend).
/// The user asked NOT to see the machinery: no countdown, no "hasn't sent yet"
/// state — the toast reads as done the moment Send is clicked, and Undo is
/// quietly available for the short hold. Same chrome as UndoToast; the Undo
/// control follows Rule #0 via `TextPillButton`.
struct SendToast: View {
    @ObservedObject var pending: PendingSend
    let onUndo: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            // A blocked "Edit Draft" on this message (AppState.editDraft) —
            // shown here, in the window-level slot, so it's visible from the
            // reader too. Unlike the capsule below it survives the hold: an
            // edit attempt while SMTP is in flight still gets its answer.
            if let notice = pending.editBlockedNotice {
                NoticeToast(notice: notice, onDismiss: {
                    if pending.editBlockedNotice?.id == notice.id { pending.editBlockedNotice = nil }
                })
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            sentCapsule
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: pending.editBlockedNotice?.id)
    }

    @ViewBuilder private var sentCapsule: some View {
        // Visible ONLY during the undo hold. The toast already said "sent!" the
        // moment Send was clicked — re-showing it undo-less when SMTP actually
        // fires read as a confusing second notification (beta feedback), so the
        // real send just closes it.
        if pending.canUndo {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle")
                    .font(.callout)
                    .foregroundStyle(Theme.accent)
                Text(title)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                TextPillButton(title: "Undo", tint: Theme.accent, filled: true, action: onUndo)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(
                Capsule(style: .continuous)
                    .fill(.regularMaterial)
                    .overlay(Capsule(style: .continuous).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
            )
            .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 4)
        }
    }

    private var title: String {
        let subject = pending.outgoing.subject.isEmpty ? "Message" : "Message “\(pending.outgoing.subject)”"
        return "\(subject) sent!"
    }
}

/// The Send Later booking ceremony (STYLEGUIDE ▸ Toasts): the composer closes
/// with no other confirmation, so this capsule lands in the bottom overlay
/// with a stroke-drawn check — "Sending later — 5:00 PM". No action button;
/// `AppState.scheduleSend` auto-dismisses it (~2.5s).
struct ScheduledSendToast: View {
    let info: AppState.ScheduledToast

    var body: some View {
        HStack(spacing: 10) {
            // Delayed past the toast's own entry spring (~0.32s) so the
            // stroke visibly draws AFTER the capsule lands.
            CheckmarkDraw(drawn: true, tint: Theme.accent, delay: 0.35)
                .frame(width: 13, height: 13)
            Text(title)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            Capsule(style: .continuous)
                .fill(.regularMaterial)
                .overlay(Capsule(style: .continuous).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
        )
        .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 4)
    }

    private var title: String {
        let sameDay = Calendar.current.isDateInToday(info.fireDate)
        let when = info.fireDate.formatted(date: sameDay ? .omitted : .abbreviated,
                                           time: .shortened)
        return "Sending later — \(when)"
    }
}

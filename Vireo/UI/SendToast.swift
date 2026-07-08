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

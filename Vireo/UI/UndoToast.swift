import SwiftUI

/// Transient "Conversation deleted · Undo" capsule shown at the bottom of the message
/// list after a reversible triage action. Auto-dismisses after a few seconds; ⌘Z stays
/// available afterward via the Edit menu. Both controls follow Rule #0 (hover + cursor)
/// by reusing `TextPillButton` / `HoverIconButton`.
struct UndoToast: View {
    let operation: UndoableOperation
    let onUndo: () -> Void
    let onDismiss: () -> Void

    /// How long the toast lingers before fading on its own.
    private static let lifetime: Duration = .seconds(6)

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.callout)
                .foregroundStyle(.secondary)
            Text(operation.toastTitle)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(1)
            TextPillButton(title: "Undo", tint: Theme.accent, filled: true, action: onUndo)
            HoverIconButton(size: CGSize(width: 22, height: 22), action: onDismiss) {
                Image(systemName: "xmark").font(.caption2).foregroundStyle(.secondary)
            }
            .help("Dismiss")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 7)
        .background(
            Capsule(style: .continuous)
                .fill(.regularMaterial)
                .overlay(Capsule(style: .continuous).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
        )
        .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 4)
        // Restart the timer whenever a new op replaces the toast (keyed by id upstream).
        .task(id: operation.id) {
            try? await Task.sleep(for: Self.lifetime)
            guard !Task.isCancelled else { return }
            onDismiss()
        }
    }

    /// SF Symbol matching the undone operation.
    private var icon: String {
        switch operation.kind {
        case .trash:       return "trash"
        case .archive:     return "archivebox"
        case .move:        return "folder"
        case .markSpam:    return "xmark.bin"
        case .markNotSpam: return "tray.and.arrow.down"
        }
    }
}

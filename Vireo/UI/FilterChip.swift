import SwiftUI
import AppKit

/// A small toggleable pill used for the message-list quick filters. Accent-filled
/// when active; subtle when off. Pointer cursor on hover, like every clickable.
/// In a narrow column (`iconOnly`, see `ListColumnLayout`) the label drops and the
/// icon carries the pill alone — the `.help` tooltip still names the filter, and
/// the hover/active/cursor contract is unchanged. One row at any width.
struct FilterChip: View {
    let filter: ListFilter
    let active: Bool
    /// Render just the icon (narrow-column mode). The label returns above the
    /// compact threshold.
    var iconOnly: Bool = false
    let action: () -> Void

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                // The icon steps up a size when it stands alone, so an icon-only
                // pill doesn't read as a stray dot.
                Image(systemName: filter.icon).font(iconOnly ? .caption : .caption2)
                if !iconOnly {
                    Text(filter.rawValue).font(.caption).fixedSize()   // never wrap the label
                }
            }
            .padding(.horizontal, 9).padding(.vertical, 4)
            .foregroundStyle(active ? Color.white : Color.secondary)
            .background(
                Capsule().fill(active ? Theme.accent
                               : (hovering ? Color.secondary.opacity(0.16) : Color.secondary.opacity(0.08)))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(active ? "Remove \(filter.rawValue) filter" : "Filter: \(filter.rawValue)")
        .onHover { inside in
            withAnimation(.easeInOut(duration: 0.12)) { hovering = inside }
            if inside {
                if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            } else if pushedCursor {
                NSCursor.pop(); pushedCursor = false
            }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}

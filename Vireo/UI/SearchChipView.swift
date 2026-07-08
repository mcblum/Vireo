import SwiftUI
import AppKit

/// A structured search token pill in the search bar: `field:value`. Click the body
/// to flip include ↔ exclude (Datadog-style), ⨯ to remove. Include = accent-filled;
/// exclude = red-tinted with a minus mark. Same hover-background + pointing-hand
/// contract as every clickable (DESIGN.md).
struct SearchChipView: View {
    let chip: SearchChip
    /// false inside a field group, where the strip shows the field label once
    /// ("from: [a] or [b]") instead of repeating it on every pill.
    var showField: Bool = true
    /// Armed for deletion by Backspace on the empty search field (two-step
    /// delete) — rendered with a ring so the next press's target is obvious.
    var armed: Bool = false
    let toggle: () -> Void
    let remove: () -> Void

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        HStack(spacing: 5) {
            Button(action: toggle) {
                HStack(spacing: 3) {
                    if chip.negated { Image(systemName: "minus.circle.fill").font(.caption2) }
                    Text(showField ? "\(chip.field):\(chip.value)" : chip.value)
                        .font(.caption.weight(.medium)).fixedSize()   // never wrap a chip
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(chip.negated ? "Excluding — click to include" : "Including — click to exclude")

            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .opacity(0.75)
                    .contentShape(Rectangle().inset(by: -3))   // small glyph, honest hit box
            }
            .buttonStyle(.plain)
            .help("Remove")
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .foregroundStyle(chip.negated ? Color.red : Color.white)
        .background(
            Capsule().fill(chip.negated
                           ? Color.red.opacity(hovering ? 0.24 : 0.15)
                           : Theme.accent.opacity(hovering ? 0.85 : 1.0))
        )
        .overlay(Capsule().stroke(Color.primary.opacity(armed ? 0.55 : 0), lineWidth: 2))
        .contentShape(Capsule())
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

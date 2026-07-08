import SwiftUI
import AppKit

/// Icon button with a full-area hit/hover target: the whole frame is clickable,
/// the pointer becomes a hand on hover, and a highlight fades in behind the icon.
struct HoverIconButton<Content: View>: View {
    var size = CGSize(width: 34, height: 32)
    var disabled = false
    let action: () -> Void
    @ViewBuilder var content: () -> Content

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Button(action: action) {
            content()
                .frame(width: size.width, height: size.height)
                .background(
                    // Always a faint box (so the hit area is clear); hover deepens it.
                    RoundedRectangle(cornerRadius: Theme.controlRadius)
                        .fill(Color.secondary.opacity(hovering && !disabled ? 0.20 : 0.08))
                )
                .contentShape(RoundedRectangle(cornerRadius: Theme.controlRadius))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { inside in
            withAnimation(.easeInOut(duration: 0.12)) { hovering = inside }
            if inside && !disabled {
                if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            } else if pushedCursor {
                NSCursor.pop(); pushedCursor = false
            }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}

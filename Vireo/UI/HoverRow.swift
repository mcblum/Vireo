import SwiftUI
import AppKit

/// The standard interactive list row. The WHOLE row is the hit target, with a
/// hover background (and pointer cursor when tappable). Trailing controls — e.g.
/// a delete button — appear on hover only. See DESIGN.md: every list of things
/// in Vireo uses this pattern.
struct HoverRow<Content: View, Trailing: View>: View {
    var selected: Bool = false
    var onTap: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content
    @ViewBuilder var trailing: () -> Trailing

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        HStack(spacing: 8) {
            content()
            Spacer(minLength: 6)
            trailing()
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            // Selection is the NEUTRAL grey of DESIGN.md rule 4 (reinforce with
            // semibold content in the caller), never an accent fill.
            RoundedRectangle(cornerRadius: Theme.controlRadius)
                .fill(selected ? Color.secondary.opacity(0.30)
                      : (hovering ? Color.secondary.opacity(0.12) : .clear))
        )
        .contentShape(Rectangle())
        .onTapGesture { onTap?() }
        .onHover { inside in
            withAnimation(.easeInOut(duration: 0.12)) { hovering = inside }
            if inside, onTap != nil {
                if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            } else if pushedCursor {
                NSCursor.pop(); pushedCursor = false
            }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}

extension HoverRow where Trailing == EmptyView {
    init(selected: Bool = false, onTap: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.init(selected: selected, onTap: onTap, content: content, trailing: { EmptyView() })
    }
}

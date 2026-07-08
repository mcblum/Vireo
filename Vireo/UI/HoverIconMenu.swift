import SwiftUI
import AppKit

/// A `Menu` with the `HoverIconButton` contract — the same always-visible faint
/// box, hover deepen, and pointing-hand cursor — so a pull-down sits flush in a
/// toolbar cluster of `HoverIconButton`s (e.g. the search bar's save menu).
/// `TriageMenu` is the row-sized sibling for triage clusters; this one matches
/// the toolbar-button look instead.
struct HoverIconMenu<Content: View, Label: View>: View {
    var size = CGSize(width: 34, height: 32)
    var help: String = ""
    @ViewBuilder var content: () -> Content
    @ViewBuilder var label: () -> Label

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Menu {
            content()
        } label: {
            label()
                .frame(width: size.width, height: size.height)
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                    .fill(Color.secondary.opacity(hovering ? 0.20 : 0.08)))
                .contentShape(RoundedRectangle(cornerRadius: Theme.controlRadius))
        }
        // .button + .plain renders our label verbatim (chip background included);
        // .borderlessButton substitutes its own label chrome and dropped it. The
        // explicit grey tint stops the app root's accent tint recoloring the icon.
        .menuStyle(.button).buttonStyle(.plain)
        .menuIndicator(.hidden).fixedSize()
        .tint(Color.secondary)
        .help(help)
        // `.onHover` doesn't fire on a Menu label — AppKit tracking area instead
        // (same workaround as TriageMenu).
        .background(HoverTracking { inside in
            withAnimation(.easeInOut(duration: 0.12)) { hovering = inside }
            if inside {
                if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            } else if pushedCursor {
                NSCursor.pop(); pushedCursor = false
            }
        })
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}

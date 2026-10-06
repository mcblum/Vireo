import SwiftUI
import AppKit

/// A compact, icon-only action button for message triage (archive, trash, flag,
/// mark-unread). Shared by the message-list rows and the reader toolbar so the
/// same verb looks and behaves identically in both places (DESIGN.md: never
/// inline a one-off — build a component and reuse it).
///
/// Always shows a faint hit area, deepens on hover, and switches to the
/// pointing-hand cursor — same contract as `HoverIconButton`, sized for a row.
struct TriageButton: View {
    /// Square hit box. 24 suits a list row; a toolbar passes
    /// `Theme.headerControlHeight` so it lines up with its neighbours.
    var side: CGFloat = 24
    let systemName: String
    let help: String
    /// When set, the icon renders in `activeTint` (e.g. an active flag).
    var active: Bool = false
    /// Color for the active state — defaults to the app accent; the flag passes amber.
    var activeTint: Color = Theme.accent
    /// On an accent-filled (selected) row: plain white icons, no faint chip — a
    /// subtle translucent-white highlight on hover instead.
    var onAccent: Bool = false
    /// Gesture-incremented pop trigger (the flag micro-bounce): the ICON pops,
    /// not the chip. 0 = never; the caller bumps it in its own action closure
    /// so a re-render can't replay it (STYLEGUIDE ▸ Motion).
    var pop: Int = 0
    let action: () -> Void

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .iconPop(trigger: pop)
                .frame(width: side, height: side)
                .foregroundStyle(foreground)
                .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(chipFill))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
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

    private var foreground: Color {
        if onAccent { return .white }
        return active ? activeTint : Color.secondary
    }

    private var chipFill: Color {
        if onAccent { return hovering ? Color.white.opacity(0.25) : .clear }
        return hovering ? Color.secondary.opacity(0.18) : Color.secondary.opacity(0.06)
    }
}

/// A `Menu` styled exactly like `TriageButton` — same faint chip, hover deepen, and
/// pointing-hand cursor — so a pull-down (e.g. "Move to folder") sits flush in a
/// triage cluster instead of reading as a bare, hover-less icon.
struct TriageMenu<Content: View>: View {
    let systemName: String
    let help: String
    var side: CGFloat = 24                                   // square hit box
    var iconFont: Font = .system(size: 12, weight: .medium)  // strip variants pass .caption2
    /// Icon color when the menu represents an ACTIVE state (e.g. the reader's
    /// pin when the sender's saved view is in effect). nil = standard secondary.
    var activeTint: Color? = nil
    /// Render on a quiet capsule TRACK (the CapsulePicker's fill) instead of
    /// the square chip — for a control sitting flush in a capsule cluster
    /// (the reader's pin; owner request 2026-08-09: beside the tall capsules
    /// the faint square read as having no hitbox at all).
    var capsuleTrack = false
    /// Optional visible text beside the icon — for a menu that needs to be
    /// discoverable without a hover (the compose footer's "Schedule" beside
    /// the clock, 0.0.76: an icon-only clock beside Send read as easy to miss
    /// if it means scheduled sending). nil = the plain icon-only chip.
    var label: String? = nil
    @ViewBuilder var content: () -> Content

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Menu {
            content()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: systemName).font(iconFont)
                if let label { Text(label).font(.callout) }
            }
                .frame(width: label == nil && !capsuleTrack ? side : nil, height: side)
                .padding(.horizontal, label != nil ? 8 : (capsuleTrack ? 11 : 0))
                .foregroundStyle(activeTint ?? Color.secondary)
                .background {
                    if capsuleTrack {
                        Capsule(style: .continuous)
                            .fill(Color.secondary.opacity(hovering ? 0.18 : 0.10))
                    } else {
                        RoundedRectangle(cornerRadius: Theme.controlRadius)
                            .fill(hovering ? Color.secondary.opacity(0.18) : Color.secondary.opacity(0.06))
                    }
                }
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        // The borderless-button menu style renders the label from the TINT,
        // not the label's foregroundStyle — activeTint must be set on both or
        // the accent silently flattens back to secondary (the pin looked grey
        // even when the saved view was live, 2026-07-29).
        .tint(activeTint ?? Color.secondary)
        .help(help)
        // `.onHover` doesn't fire on a Menu label — track hover with an AppKit
        // tracking area instead so this icon deepens + shows the hand like its siblings.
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

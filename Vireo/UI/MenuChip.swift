import SwiftUI
import AppKit

/// A LABELED pull-down — leading icon, title, trailing disclosure glyph — for a
/// control whose job is to SHOW a current state and change it from a panel:
/// the message list's View menu (2026-10-02). STYLEGUIDE ▸ Buttons & icons ▸ `MenuChip`.
///
/// Two looks, never a third:
/// - **idle** — `secondary` 0.08 fill (0.18 hover), secondary text: a quiet
///   control that must never read as a selected row.
/// - **active** — `Theme.accent` fill, white text: "something is narrowing
///   what you see" (the View menu while list filters are on). Accent is the
///   app's selection/active colour (STYLEGUIDE ▸ accent fill is reserved for).
///
/// The content opens in a transient POPOVER (usually a `MenuPanel`), not an
/// NSMenu (owner review 2026-10-02): a native menu can't draw Vireo's
/// selection bar, and mixed checkmark/icon gutters never lined up. Esc or a
/// click outside closes it; the content decides whether a pick closes it.
/// Hover deepen + pointing hand like every clickable (Rule #0).
struct MenuChip<Content: View>: View {
    let title: String
    /// Shorter text for a narrow column — shown INSTEAD of `title` when set;
    /// "" = icon only. `title` stays the accessibility label either way.
    var compactTitle: String? = nil
    var systemImage: String? = nil
    /// Custom icon tint (an account's / group's colour). nil = follows the text.
    var iconColor: Color? = nil
    /// Accent-filled "something is on" state.
    var active = false
    /// Stretch to the container's width with the disclosure glyph pinned to
    /// the trailing edge. Otherwise hugs its label.
    var fillsWidth = false
    /// `chevron.up.chevron.down` for a selector (pick one of N),
    /// `chevron.down` for an action/options menu.
    var indicator = "chevron.down"
    var height: CGFloat = Theme.headerControlHeight
    var help: String
    var accessibilityID: String? = nil
    @ViewBuilder var content: () -> Content

    @State private var hovering = false
    @State private var pushedCursor = false
    @State private var presented = false
    /// When the popover last closed. A click on the chip while it's open first
    /// dismisses the (transient) popover, then lands on the chip — without
    /// this the same click would reopen it.
    @State private var closedAt = Date.distantPast

    var body: some View {
        Button {
            guard MenuChipToggle.shouldOpen(presented: presented, closedAt: closedAt, now: Date()) else {
                presented = false
                return
            }
            presented = true
        } label: {
            chipLabel
        }
        .buttonStyle(.plain)
        .modifier(HugUnlessFilling(fillsWidth: fillsWidth))
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            content()
        }
        .onChange(of: presented) { _, isOpen in
            if !isOpen { closedAt = Date() }
        }
        .help(help)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isButton)
        .modifier(OptionalAccessibilityID(id: accessibilityID))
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

    private var chipLabel: some View {
        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.callout)
                    .foregroundStyle(active ? Color.white : (iconColor ?? Color.secondary))
            }
            let shown = compactTitle ?? title
            if !shown.isEmpty {
                Text(shown)
                    .font(.callout.weight(active ? .semibold : .regular))
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(active ? Color.white : Color.primary)
            }
            if fillsWidth { Spacer(minLength: 4) }
            Image(systemName: indicator)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(active ? Color.white.opacity(0.85) : Color.secondary)
        }
        .padding(.horizontal, 9)
        .frame(maxWidth: fillsWidth ? .infinity : nil, alignment: .leading)
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(fill))
        .contentShape(RoundedRectangle(cornerRadius: Theme.controlRadius))
    }

    private var fill: Color {
        if active { return hovering ? Theme.accent.opacity(0.85) : Theme.accent }
        return Color.secondary.opacity(hovering ? 0.18 : 0.08)
    }
}

/// Whether a chip click opens its popover (pure, pinned by MenuChipToggleTests):
/// not while it's open (that click closes it), and not in the instant after a
/// transient dismiss — the dismissing click is the same click on the chip.
enum MenuChipToggle {
    static let reopenGuard: TimeInterval = 0.3

    static func shouldOpen(presented: Bool, closedAt: Date, now: Date) -> Bool {
        !presented && now.timeIntervalSince(closedAt) > reopenGuard
    }
}

/// `.fixedSize()` for a hugging chip; nothing for one that fills its width.
private struct HugUnlessFilling: ViewModifier {
    let fillsWidth: Bool
    func body(content: Content) -> some View {
        if fillsWidth { content } else { content.fixedSize() }
    }
}

private struct OptionalAccessibilityID: ViewModifier {
    let id: String?
    func body(content: Content) -> some View {
        if let id { content.accessibilityIdentifier(id) } else { content }
    }
}

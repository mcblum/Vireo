import SwiftUI
import AppKit

/// A LABELED toolbar action with `TriageButton`'s hover contract (faint chip
/// hit area, hover deepen, pointing-hand cursor) — for an action that reads
/// better as icon + text than as a bare icon (a labeled action sitting beside
/// icon-only siblings, a quiet secondary control that shouldn't visually
/// compete with a `.borderedProminent` primary). Same shape as the reader's
/// `HoverChipButton` (`Features/Reader/ReaderToolbarControls.swift`) — this is
/// the promoted `UI/` version (STYLEGUIDE ▸ "need something that doesn't
/// exist yet? spec it first"), used by the compose top bar's "Close" and the
/// footer's demoted "Discard" (0.0.76). Named differently from the reader's
/// copy on purpose: Swift doesn't allow two top-level types sharing a name in
/// one module even when one is `private`, and that file is out of scope for
/// this change — see STYLEGUIDE for the follow-up to consolidate them.
struct ChipActionButton: View {
    let title: String
    let systemImage: String
    var iconOnly = false
    /// The faint resting box. On by default — it advertises the hit area, which
    /// is why this component has one at all. Off for a chip that shouldn't
    /// advertise itself: the compose footer's Discard reads as a button you
    /// might press by accident when it carries a pill next to Send (owner,
    /// 2026-09-19). The hover fill is unaffected either way, so the control
    /// still answers rule #0 the moment a pointer is near it.
    var showsRestingFill = true
    let action: () -> Void

    /// A disabled chip goes well past the system's own dimming, which on a
    /// `.plain` button with custom content is barely a change — an off control
    /// that still reads as live is worse than no control (owner, 2026-09-20).
    private static let disabledOpacity: Double = 0.35

    /// Reads `.disabled(_:)` applied by ANY ancestor, which is where callers
    /// put it — the modifier writes this environment value down the tree.
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false
    @State private var pushedCursor = false

    /// Hover only counts while the control can actually be pressed.
    private var isHot: Bool { hovering && isEnabled }

    var body: some View {
        Button(action: action) {
            Group {
                if iconOnly {
                    Label(title, systemImage: systemImage).labelStyle(.iconOnly)
                        .frame(width: 24, height: 24)
                } else {
                    Label(title, systemImage: systemImage)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                }
            }
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                .fill(isHot ? Color.secondary.opacity(0.18)
                            : Color.secondary.opacity(showsRestingFill ? 0.06 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : Self.disabledOpacity)
        .fixedSize()   // labels never wrap/truncate (toolbar rule)
        .help(title)
        .accessibilityLabel(title)
        .onHover { inside in
            withAnimation(.easeInOut(duration: 0.12)) { hovering = inside }
            if inside, isEnabled {
                if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            } else if pushedCursor {
                NSCursor.pop(); pushedCursor = false
            }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}

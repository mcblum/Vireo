import SwiftUI
import AppKit

/// A LABELED toolbar action with `TriageButton`'s hover contract (faint chip
/// hit area, hover deepen, pointing-hand cursor) — for an action that reads
/// better as icon + text than as a bare icon (a labeled action sitting beside
/// icon-only siblings, a quiet secondary control that shouldn't visually
/// compete with a `.borderedProminent` primary). Same shape as the reader's
/// private `HoverChipButton` (`Features/Reader/ReaderView.swift`) — this is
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
    let action: () -> Void

    @State private var hovering = false
    @State private var pushedCursor = false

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
                .fill(hovering ? Color.secondary.opacity(0.18) : Color.secondary.opacity(0.06)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()   // labels never wrap/truncate (toolbar rule)
        .help(title)
        .accessibilityLabel(title)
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

import SwiftUI
import AppKit

/// A LABELED toolbar action with `TriageButton`'s hover contract — faint chip
/// always visible as the hit area, deepens on hover, pointing-hand cursor
/// (STYLEGUIDE Rule #0). Sized by its label rather than the fixed square, for
/// the reply cluster's Reply / Reply All / Forward; `iconOnly` collapses to
/// the icon on narrow panes.
struct HoverChipButton: View {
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
                        .frame(width: Theme.headerControlHeight, height: Theme.headerControlHeight)
                } else {
                    Label(title, systemImage: systemImage)
                        .padding(.horizontal, 8)
                        .frame(height: Theme.headerControlHeight)
                }
            }
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                .fill(hovering ? Color.secondary.opacity(0.18) : Color.secondary.opacity(0.06)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()   // labels never wrap/truncate (toolbar rule)
        .help(title)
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

/// A LABELED pulldown ("More ⌄") with `TriageMenu`'s hover contract — the
/// reader toolbar's one destination for occasional message actions (0.0.76
/// decluttering pass — STYLEGUIDE ▸ Button taxonomy). Deliberately a text
/// label + chevron, not another anonymous icon: a design review called out
/// the old icon-only "…" as carrying its whole meaning in a tooltip. Sized by
/// its content like `HoverChipButton`, not the fixed square `HoverIconMenu`/
/// `TriageMenu` use — "More" needs more room than a single glyph.
/// `iconOnly` (the reader's compact stage, `ReaderColumnLayout`) falls back
/// to a bare "…" glyph — the one place this control goes icon-only, since
/// there's no room for the word at all.
struct MoreActionsChip<Content: View>: View {
    var iconOnly = false
    @ViewBuilder var content: () -> Content

    @State private var hovering = false
    @State private var pushedCursor = false

    var body: some View {
        Menu {
            content()
        } label: {
            Group {
                if iconOnly {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: Theme.headerControlHeight, height: Theme.headerControlHeight)
                } else {
                    HStack(spacing: 3) {
                        Text("More").font(.callout)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                    .padding(.horizontal, 8)
                    .frame(height: Theme.headerControlHeight)
                }
            }
            .foregroundStyle(Color.secondary)
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                .fill(hovering ? Color.secondary.opacity(0.18) : Color.secondary.opacity(0.06)))
            .contentShape(Rectangle())
        }
        // .button + .plain renders the label VERBATIM, chip included — the
        // HoverIconMenu recipe. .borderlessButton substituted its own label
        // chrome: the chip vanished and the chevron jumped in front of the
        // word, so "More" sat boxless beside a row of boxed controls
        // (2026-10-04).
        .menuStyle(.button).buttonStyle(.plain)
        .menuIndicator(.hidden).fixedSize()
        .tint(Color.secondary)
        .help("More actions")
        .accessibilityLabel("More actions")
        // `.onHover` doesn't fire on a Menu label — AppKit tracking area
        // instead (same workaround as TriageMenu/HoverIconMenu).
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

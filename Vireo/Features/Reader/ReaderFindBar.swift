import SwiftUI
import AppKit

/// Mounts the ⌘F find bar when active — its own tiny view so ONLY it observes
/// `ReaderFindModel` and re-renders on find churn (per-keystroke query edits,
/// match stepping). ReaderView renders this host unconditionally in the main
/// reader but must never observe the model itself, and the standalone message
/// windows never mount it at all (⌘F drives the MAIN window's reader — the
/// Message-menu convention).
struct ReaderFindBarHost: View {
    @EnvironmentObject var find: ReaderFindModel

    var body: some View {
        if find.isVisible {
            ReaderFindBar(find: find)
            Divider()
        }
    }
}

/// The reader's find-in-message bar — the full-width reader-top strip (the
/// summary strip's geometry idiom: 24pt content row, gutter padding, a quiet
/// wash). Field mirrors the list search bar's inline-field idiom (magnifier +
/// plain field in a quaternary box); prev/next/done are `HoverIconButton`s.
/// Enter = next, ⇧Enter = previous, Esc closes and clears the highlight.
struct ReaderFindBar: View {
    @ObservedObject var find: ReaderFindModel
    @FocusState private var fieldFocused: Bool

    var body: some View {
        HStack(spacing: 8) {
            field
            if let counter = ReaderFindModel.counterText(current: find.currentMatch,
                                                         total: find.totalMatches) {
                Text(counter)
                    .font(.callout).monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            HoverIconButton(size: CGSize(width: 22, height: 22),
                            disabled: noMatches,
                            action: find.findPrevious) {
                Image(systemName: "chevron.up")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }
            .help("Previous match (⇧⌘G)")
            HoverIconButton(size: CGSize(width: 22, height: 22),
                            disabled: noMatches,
                            action: find.findNext) {
                Image(systemName: "chevron.down")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }
            .help("Next match (⌘G)")
            HoverIconButton(size: CGSize(width: 22, height: 22),
                            action: find.dismiss) {
                Image(systemName: "xmark")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }
            .help("Done (Esc)")
        }
        .frame(height: 24)
        .padding(.horizontal, Theme.gutter).padding(.vertical, 4)
        .background(Color.secondary.opacity(0.07))
        .onAppear { fieldFocused = true }
        // ⌘F while the bar is already open refocuses the field.
        .onChange(of: find.focusToken) { fieldFocused = true }
    }

    /// The inline search field — the list search-bar field idiom (chrome, not
    /// a form: placeholder-as-label is the convention here, like "Search all
    /// mail"). The inline clear "✕" is a plain button inside the box, per the
    /// STYLEGUIDE's documented inline-field-affordance exception.
    private var field: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Find in message", text: $find.query)
                .textFieldStyle(.plain)
                .font(.callout)
                .focused($fieldFocused)
                .onSubmit {
                    // Return steps forward; ⇧Return steps back (the field
                    // submits either way — read the modifier off the event).
                    if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                        find.findPrevious()
                    } else {
                        find.findNext()
                    }
                }
                // Esc belt only — the PRIMARY Esc route is ReaderView's
                // AppKit key monitor (handleEscapeKey), which catches the
                // key wherever focus sits; onExitCommand proved unreliable
                // even with the field focused (owner live test 2026-07-20).
                // Both land in the same equality-guarded dismiss().
                .onExitCommand { find.dismiss() }
                .accessibilityIdentifier("find.field")
            if !find.query.isEmpty {
                Button { find.query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain).foregroundStyle(.tertiary)
                .help("Clear")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
            .fill(.quaternary.opacity(0.5)))
        .frame(maxWidth: 320)
    }

    private var noMatches: Bool { (find.totalMatches ?? 0) == 0 }
}

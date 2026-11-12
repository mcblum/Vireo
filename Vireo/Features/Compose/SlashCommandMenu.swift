import SwiftUI

/// The slash-command palette, drawn over the editor at the caret. Keyboard
/// navigation (arrows / Return / Tab / Esc) is handled in the editor's
/// doCommandBy; this view renders the list and supports mouse selection.
struct SlashCommandMenu: View {
    @ObservedObject var controller: RichTextController

    /// Our own measured height, filled in on the first layout pass.
    @State private var height: CGFloat = 0

    /// Where the palette sits relative to the caret. Below by default; above
    /// only when it will not fit below; never ON the caret, and never outside
    /// the editor's visible area — escaping upward is how it ended up drawn
    /// over the To and Subject rows (owner report, 2026-09-18). A caret
    /// scrolled out of view converts to a negative y, which is what made the
    /// unclamped version escape.
    ///
    /// Pure, so SlashCommandPlacementTests can pin it.
    nonisolated static func originY(caretMinY: CGFloat, caretMaxY: CGFloat,
                                    menuHeight: CGFloat, available: CGFloat,
                                    gap: CGFloat = 6) -> CGFloat {
        let below = caretMaxY + gap
        let fitsBelow = available <= 0 || below + menuHeight <= available
        if fitsBelow { return max(0, below) }
        let above = caretMinY - gap - menuHeight
        if above >= 0 { return above }
        // Neither side fits: below, clamped into view. Clipped beats covering
        // what you are typing.
        return max(0, min(below, max(0, available - menuHeight)))
    }

    var body: some View {
        if controller.slashVisible, let rect = controller.slashCaretRect {
            let cmds = controller.filteredSlashCommands
            VStack(alignment: .leading, spacing: 0) {
                if cmds.isEmpty {
                    Text("No matching commands")
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                } else {
                    ForEach(Array(cmds.enumerated()), id: \.element.id) { idx, cmd in
                        // A header precedes the first row of each group — cmds
                        // is already grouped in display order (formatting,
                        // then templates), so a group change only ever needs
                        // to compare with the previous row (design review,
                        // 0.0.76: "small group labels would make this easier
                        // to predict").
                        if idx == 0 || cmds[idx - 1].group != cmd.group {
                            groupHeader(cmd.group)
                        }
                        SlashCommandRow(cmd: cmd, selected: idx == controller.slashSelection,
                                       onCommit: { controller.commitSlash(cmd) },
                                       onHoverSelect: { controller.slashSelection = idx })
                    }
                }
            }
            .frame(width: 270, alignment: .leading)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.radius))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Color.secondary.opacity(0.18)))
            .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
            // Measure ourselves so placement knows whether we fit below the
            // caret. A .background GeometryReader reads the size WITHOUT
            // changing the layout — wrapping the palette in one instead makes
            // it greedy, which expands the enclosing ZStack and throws the
            // offset off entirely.
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { height = g.size.height }
                    .onChange(of: g.size.height) { height = $0 }
            })
            // Anchor relative to the "/" caret. Origin matches the editor
            // overlay's top-leading; rect is in editor-content coordinates.
            .offset(x: EmojiPickerMenu.originX(caretMinX: rect.minX, menuWidth: 270,
                                               available: controller.slashViewportWidth),
                    y: Self.originY(caretMinY: rect.minY, caretMaxY: rect.maxY,
                                    menuHeight: height,
                                    available: controller.slashViewportHeight))
        }
    }

    private func groupHeader(_ group: SlashCommandGroup) -> some View {
        Text(group.label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 15)
            .padding(.top, 6).padding(.bottom, 3)
    }
}

/// One row. A `struct` (not a function returning `some View`) so it can own
/// its own hover/cursor `@State` — Rule #0 (STYLEGUIDE): every clickable
/// thing gets a hover background AND a pointing-hand cursor, same push/pop
/// pattern as `HoverIconButton`.
private struct SlashCommandRow: View {
    let cmd: SlashCommand
    let selected: Bool
    let onCommit: () -> Void
    let onHoverSelect: () -> Void

    @State private var pushedCursor = false

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: cmd.icon)
                .font(.system(size: 13))
                .frame(width: 22)
                .foregroundStyle(selected ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
            VStack(alignment: .leading, spacing: 1) {
                Text(cmd.title).font(.callout)
                // Omitted entirely when nil — a row whose title already says
                // everything doesn't need a second line repeating it (design
                // review, 0.0.76: "several subtitles merely restate the
                // label"). A template row's subtitle is a short body preview,
                // so it gets a few lines instead of one.
                if let subtitle = cmd.subtitle {
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(cmd.group == .templates ? 3 : 1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
            .fill(selected ? Theme.accent.opacity(0.16) : Color.clear))
        .padding(.horizontal, 5)
        .contentShape(Rectangle())
        .onTapGesture(perform: onCommit)
        .onHover { inside in
            if inside {
                onHoverSelect()
                if !pushedCursor { NSCursor.pointingHand.push(); pushedCursor = true }
            } else if pushedCursor {
                NSCursor.pop(); pushedCursor = false
            }
        }
        .onDisappear { if pushedCursor { NSCursor.pop(); pushedCursor = false } }
    }
}

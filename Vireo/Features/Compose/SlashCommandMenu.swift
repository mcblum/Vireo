import SwiftUI

/// The slash-command palette, drawn over the editor at the caret. Keyboard
/// navigation (arrows / Return / Tab / Esc) is handled in the editor's
/// doCommandBy; this view renders the list and supports mouse selection.
struct SlashCommandMenu: View {
    @ObservedObject var controller: RichTextController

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
            // Anchor just below the "/" caret. Origin matches the editor overlay's
            // top-leading; rect is in editor-content coordinates.
            .offset(x: rect.minX, y: rect.maxY + 6)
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

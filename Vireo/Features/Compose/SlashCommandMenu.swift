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
                        row(cmd, selected: idx == controller.slashSelection)
                            .contentShape(Rectangle())
                            .onTapGesture { controller.commitSlash(cmd) }
                            .onHover { if $0 { controller.slashSelection = idx } }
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

    private func row(_ cmd: SlashCommand, selected: Bool) -> some View {
        HStack(spacing: 11) {
            Image(systemName: cmd.icon)
                .font(.system(size: 13))
                .frame(width: 22)
                .foregroundStyle(selected ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
            VStack(alignment: .leading, spacing: 1) {
                Text(cmd.title).font(.callout)
                Text(cmd.subtitle).font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
            .fill(selected ? Theme.accent.opacity(0.16) : Color.clear))
        .padding(.horizontal, 5)
    }
}

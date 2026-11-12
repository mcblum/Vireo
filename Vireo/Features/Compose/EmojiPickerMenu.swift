import SwiftUI

/// The `/emoji` picker, drawn over the editor at the caret like the slash
/// menu. The search line is an ordinary text field that takes focus when the
/// picker opens (select all, delete, paste all act on the search, never on
/// the message); its command keys go to RichTextController.handleEmojiKey.
struct EmojiPickerMenu: View {
    @ObservedObject var controller: RichTextController

    @State private var height: CGFloat = 0

    private static let cell: CGFloat = 32
    private static let width: CGFloat = cell * CGFloat(EmojiGrid.columns) + 16
    private static let gridHeight: CGFloat = 216

    /// Left edge: at the caret, pulled back in when the picker would run off
    /// the editor's right side. Pure, so the tests can pin it.
    nonisolated static func originX(caretMinX: CGFloat, menuWidth: CGFloat, available: CGFloat,
                                    margin: CGFloat = 8) -> CGFloat {
        guard available > 0 else { return max(0, caretMinX) }
        return max(0, min(caretMinX, available - menuWidth - margin))
    }

    var body: some View {
        if controller.emojiVisible, let rect = controller.emojiCaretRect {
            let content = controller.emojiContent
            let flat = content.flat
            VStack(alignment: .leading, spacing: 0) {
                searchLine
                Divider().opacity(0.5)
                if flat.isEmpty {
                    Text("No emoji match \u{201C}\(controller.emojiQuery)\u{201D}")
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(.horizontal, 12).padding(.vertical, 14)
                } else {
                    grid(content)
                    Divider().opacity(0.5)
                    footer(flat)
                }
            }
            .frame(width: Self.width, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.radius))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Color.secondary.opacity(0.18)))
            .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
            // Measured without changing layout — see SlashCommandMenu.
            .background(GeometryReader { g in
                Color.clear
                    .onAppear { height = g.size.height }
                    .onChange(of: g.size.height) { height = $0 }
            })
            .offset(x: Self.originX(caretMinX: rect.minX, menuWidth: Self.width,
                                    available: controller.slashViewportWidth),
                    y: SlashCommandMenu.originY(caretMinY: rect.minY, caretMaxY: rect.maxY,
                                                menuHeight: height,
                                                available: controller.slashViewportHeight))
        }
    }

    /// A real text field, focused on appear. Losing focus to a click elsewhere
    /// closes the picker without pulling focus back.
    private var searchLine: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(.secondary)
            AutoFocusTextField(
                placeholder: "Search emoji",
                text: Binding(get: { controller.emojiQuery },
                              set: { controller.setEmojiQuery($0) }),
                onCommand: { controller.handleEmojiKey($0) },
                onEndEditing: { controller.dismissEmojiPicker(refocus: false) })
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func grid(_ content: EmojiPickerContent) -> some View {
        let columns = Array(repeating: GridItem(.fixed(Self.cell), spacing: 0), count: EmojiGrid.columns)
        var base = 0
        let offsets: [Int] = content.sections.map { section in
            defer { base += section.entries.count }
            return base
        }
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(content.sections.enumerated()), id: \.offset) { sectionIndex, section in
                        if let title = section.title {
                            Text(title)
                                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                                .padding(.horizontal, 6).padding(.top, 6).padding(.bottom, 2)
                        }
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 0) {
                            ForEach(Array(section.entries.enumerated()), id: \.offset) { i, entry in
                                let index = offsets[sectionIndex] + i
                                EmojiCell(emoji: entry.emoji, size: Self.cell,
                                          selected: index == controller.emojiSelection,
                                          onCommit: { controller.commitEmoji(entry.emoji) },
                                          onHoverSelect: { controller.emojiSelection = index })
                                    .id(index)
                            }
                        }
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
            }
            .frame(height: Self.gridHeight)
            .onChange(of: controller.emojiSelection) { proxy.scrollTo($0) }
            .onChange(of: controller.emojiQuery) { _ in proxy.scrollTo(0, anchor: .top) }
        }
    }

    private func footer(_ flat: [EmojiEntry]) -> some View {
        let selected = flat.indices.contains(controller.emojiSelection) ? flat[controller.emojiSelection] : nil
        return HStack(spacing: 6) {
            Text(selected?.name.capitalized ?? " ").lineLimit(1)
            Spacer(minLength: 0)
            Text("Return to insert")
        }
        .font(.caption2).foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }
}

/// One emoji. A struct so it owns its cursor state (STYLEGUIDE Rule #0: a
/// clickable thing gets a hover background and a pointing-hand cursor).
private struct EmojiCell: View {
    let emoji: String
    let size: CGFloat
    let selected: Bool
    let onCommit: () -> Void
    let onHoverSelect: () -> Void

    @State private var pushedCursor = false

    var body: some View {
        Text(emoji)
            .font(.system(size: 20))
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: Theme.controlRadius)
                .fill(selected ? Theme.accent.opacity(0.22) : Color.clear))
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

import AppKit

/// What the `/emoji` picker is showing: one section of search results, or the
/// browse view (Frequently used, then everything).
struct EmojiPickerContent: Equatable {
    struct Section: Equatable {
        let title: String?
        let entries: [EmojiEntry]
    }
    let sections: [Section]

    var flat: [EmojiEntry] { sections.flatMap(\.entries) }
    var sectionSizes: [Int] { sections.map(\.entries.count) }

    /// Pure, so EmojiPickerTests can pin it.
    static func make(query: String, catalog: [EmojiEntry], frequent: [String],
                     usage: [String: Int]) -> EmojiPickerContent {
        if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            return EmojiPickerContent(sections: [
                Section(title: nil, entries: EmojiSearch.results(for: query, in: catalog, usage: usage)),
            ])
        }
        let byEmoji = Dictionary(catalog.map { ($0.emoji, $0) }, uniquingKeysWith: { first, _ in first })
        let used = frequent.compactMap { byEmoji[$0] }
        var sections: [Section] = []
        if !used.isEmpty { sections.append(Section(title: "Frequently used", entries: used)) }
        sections.append(Section(title: used.isEmpty ? nil : "All emoji", entries: catalog))
        return EmojiPickerContent(sections: sections)
    }
}

/// What a key pressed in the picker's search field does.
enum EmojiPickerKeyAction: Equatable {
    case move(dx: Int, dy: Int)
    case commit
    case close
    /// The search field's own editing (typing, select all, delete…).
    case passThrough

    /// Pure, so EmojiPickerTests can pin it. Arrows walk the grid, Return or
    /// Tab inserts, Esc closes, and a delete with nothing left to delete
    /// closes too. Everything else belongs to the text field.
    static func action(for selector: Selector, queryIsEmpty: Bool) -> EmojiPickerKeyAction {
        switch selector {
        case #selector(NSResponder.moveLeft(_:)):  return .move(dx: -1, dy: 0)
        case #selector(NSResponder.moveRight(_:)): return .move(dx: 1, dy: 0)
        case #selector(NSResponder.moveUp(_:)):    return .move(dx: 0, dy: -1)
        case #selector(NSResponder.moveDown(_:)):  return .move(dx: 0, dy: 1)
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertTab(_:)): return .commit
        case #selector(NSResponder.cancelOperation(_:)): return .close
        case #selector(NSResponder.deleteBackward(_:)),
             #selector(NSResponder.deleteWordBackward(_:)),
             #selector(NSResponder.deleteToBeginningOfLine(_:)):
            return queryIsEmpty ? .close : .passThrough
        default: return .passThrough
        }
    }
}

/// The `/emoji` picker (0.0.89): a caret-anchored popup with an ordinary search
/// field that takes focus, over a grid. Typing filters, arrows move, Return or
/// Tab inserts, Esc (or a delete on an empty search) closes and hands focus
/// back to the editor. Stored state lives on the controller (extensions can't
/// hold it); EmojiPickerMenu renders it.
extension RichTextController {

    /// The slash menu's entry. Runs after the typed "/emoji" is removed, so the
    /// caret is where the emoji will go.
    static let emojiSlashCommand = SlashCommand(
        id: "emoji", title: "Emoji", subtitle: "Search and insert an emoji",
        icon: "face.smiling", group: .insert,
        keywords: ["emoji", "emojis", "emoticon", "smiley"],
        run: { $0.openEmojiPicker() })

    var emojiContent: EmojiPickerContent {
        EmojiPickerContent.make(query: emojiQuery, catalog: EmojiCatalog.all,
                                frequent: EmojiUsageStore.frequent(), usage: EmojiUsageStore.counts())
    }

    func openEmojiPicker() {
        guard let tv = textView else { return }
        let caret = tv.selectedRange().location
        emojiLocation = caret
        emojiQuery = ""
        emojiSelection = 0
        emojiCaretRect = caretRect(at: caret)
        let viewport = tv.enclosingScrollView?.contentView.bounds.size ?? .zero
        slashViewportHeight = viewport.height
        slashViewportWidth = viewport.width
        emojiVisible = true
    }

    /// Close the picker. `refocus` hands the keyboard back to the editor; pass
    /// false when focus already went somewhere else (a click in another field).
    func dismissEmojiPicker(refocus: Bool = true) {
        guard emojiVisible else { return }
        emojiVisible = false
        emojiQuery = ""
        emojiCaretRect = nil
        if refocus, let tv = textView, tv.window?.firstResponder !== tv {
            tv.window?.makeFirstResponder(tv)
        }
    }

    /// The caret left the spot the picker was opened at (an edit from
    /// outside): close rather than insert somewhere unexpected.
    func updateEmojiState() {
        guard emojiVisible, let tv = textView else { return }
        let sel = tv.selectedRange()
        if sel.length != 0 || sel.location != emojiLocation { dismissEmojiPicker(refocus: false) }
    }

    /// The search field's text changed: the best match is selected again.
    func setEmojiQuery(_ query: String) {
        guard query != emojiQuery else { return }
        emojiQuery = query
        emojiSelection = 0
    }

    /// A command key in the search field. True = handled here.
    func handleEmojiKey(_ selector: Selector) -> Bool {
        switch EmojiPickerKeyAction.action(for: selector, queryIsEmpty: emojiQuery.isEmpty) {
        case .move(let dx, let dy): moveEmojiSelection(dx: dx, dy: dy); return true
        case .commit: commitEmojiSelected(); return true
        case .close: dismissEmojiPicker(); return true
        case .passThrough: return false
        }
    }

    func moveEmojiSelection(dx: Int, dy: Int) {
        emojiSelection = EmojiGrid.move(from: emojiSelection, dx: dx, dy: dy,
                                        sections: emojiContent.sectionSizes)
    }

    func commitEmojiSelected() {
        let flat = emojiContent.flat
        guard flat.indices.contains(emojiSelection) else { return }
        commitEmoji(flat[emojiSelection].emoji)
    }

    /// Insert at the caret as ordinary typing (one undoable edit, wearing the
    /// typing attributes) and remember the pick.
    func commitEmoji(_ emoji: String) {
        guard let tv = textView else { return }
        dismissEmojiPicker()   // first: hands focus back to the editor
        EmojiUsageStore.record(emoji)
        tv.insertText(emoji, replacementRange: tv.selectedRange())
    }
}

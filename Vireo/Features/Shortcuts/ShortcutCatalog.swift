import Foundation

/// One row of the Keyboard Shortcuts reference: what it does + the keys,
/// both as display strings ("Archive" / "E", "Send" / "⌘↩").
struct ShortcutEntry: Equatable, Identifiable {
    let action: String
    let keys: String
    var id: String { action }
}

/// A titled group of shortcuts, with an optional quiet footnote line under the
/// header ("With the message list focused…").
struct ShortcutSection: Equatable, Identifiable {
    let title: String
    let footnote: String?
    let entries: [ShortcutEntry]
    var id: String { title }
}

/// The source of truth for Edit ▸ Keyboard Shortcuts… (ShortcutsView renders it).
///
/// This catalog is a DESCRIPTION of bindings that live elsewhere — each entry's
/// comment names the code that actually implements it, so a future change over
/// there must update the entry here (and vice versa). It is deliberately pure
/// data: when shortcuts become editable, this becomes the default set.
enum ShortcutCatalog {

    static let sections: [ShortcutSection] = [

        ShortcutSection(
            title: "Navigation",
            footnote: "Arrows move with the message list focused; J/K work anywhere in the window.",
            entries: [
                // Native NSTableView arrow handling — PMTableView.keyDown falls
                // through to super for arrows (ThreadTableCells.swift).
                ShortcutEntry(action: "Next / previous conversation", keys: "↓ / ↑"),
                // PMTableView.keyDown "j"/"k" → onMove(±1); reaches the handler from
                // anywhere in the window via ListKeyFallback (ThreadTableCells.swift).
                ShortcutEntry(action: "Next / previous (vim style)", keys: "J / K"),
                // PMTableView.keyDown ⌘A → onSelectAll (ThreadTableCells.swift).
                ShortcutEntry(action: "Select all conversations", keys: "⌘A"),
            ]),

        ShortcutSection(
            title: "Triage",
            footnote: "Anywhere in the window (outside a text field) — each acts on every selected conversation.",
            entries: [
                // ThreadListActions.handleTriageChar — single-key triage verbs. Keys
                // arrive via PMTableView.keyDown (list focused) or the window-level
                // ListKeyFallback monitor (focus in the reader or elsewhere).
                ShortcutEntry(action: "Archive", keys: "E"),
                // handleTriageChar "#"; delete/forward-delete via PMTableView.keyDown
                // (codes 51/117) and the reader's delete monitor
                // (ReaderView.handleDeleteKey — trashes the focused message).
                ShortcutEntry(action: "Trash", keys: "# / ⌫"),
                // handleTriageChar "!" — context-aware via the MessageActions
                // oracle: rescues in spam views, marks everywhere else.
                ShortcutEntry(action: "Mark as spam / rescue from spam", keys: "!"),
                ShortcutEntry(action: "Flag / unflag", keys: "S"),
                ShortcutEntry(action: "Mark read / unread", keys: "U"),
                ShortcutEntry(action: "Reply", keys: "R"),
                ShortcutEntry(action: "Reply all", keys: "A"),
                ShortcutEntry(action: "Forward", keys: "F"),
            ]),

        ShortcutSection(
            title: "Compose",
            footnote: "Markdown fires as you type: # and ## headings, > quote, "
                + "- and 1. lists, **bold**, *italic*, ~~strike~~, `code`.",
            entries: [
                // ComposeView's Send button (.keyboardShortcut(.return, [.command])).
                ShortcutEntry(action: "Send", keys: "⌘↩"),
                // RichTextView doCommandBy insertNewline(soft:) — soft line break.
                ShortcutEntry(action: "Line break within a paragraph", keys: "⇧↩"),
                // RichTextController.updateSlashState — "/" at a line start
                // (or after whitespace) opens the block-format palette.
                ShortcutEntry(action: "Slash menu (at a line start)", keys: "/"),
                // PMDropTextView.performKeyEquivalent → linkHandler (LinkEntryField).
                ShortcutEntry(action: "Add a link", keys: "⌘K"),
                // VireoApp.swift PlainTextCommands (Edit menu) → PMDropTextView
                // pasteWithoutFormatting / removeFormatting → PlainFormatting.
                ShortcutEntry(action: "Paste without formatting", keys: "⇧⌘V"),
                ShortcutEntry(action: "Remove formatting from the selection", keys: "⌘\\"),
                // RichTextView doCommandBy insertTab/insertBacktab → handleTab/handleBacktab.
                ShortcutEntry(action: "Indent / outdent list item", keys: "⇥ / ⇧⇥"),
                // ComposeView's minimize chevron (.keyboardShortcut(.cancelAction)).
                ShortcutEntry(action: "Minimize to a draft pill", keys: "⎋"),
            ]),

        ShortcutSection(
            title: "Everywhere",
            footnote: nil,
            entries: [
                // VireoApp.swift CommandGroup(replacing: .newItem).
                ShortcutEntry(action: "New message", keys: "⌘N"),
                // SyncNowCommand (VireoApp.swift) — File ▸ Sync Now. ⌘R is Reply.
                ShortcutEntry(action: "Sync mail now", keys: "⇧⌘N"),
                // FindMenuCommands (VireoApp.swift) — reader find bar.
                ShortcutEntry(action: "Find in message", keys: "⌘F"),
                ShortcutEntry(action: "Next / previous match", keys: "⌘G / ⇧⌘G"),
                // MessageMenuCommands (VireoApp.swift) — Message menu reply verbs.
                ShortcutEntry(action: "Reply / reply all", keys: "⌘R / ⇧⌘R"),
                // UndoRedoCommands (VireoApp.swift) — mailbox ops + text editors.
                ShortcutEntry(action: "Undo / redo", keys: "⌘Z / ⇧⌘Z"),
                // SaveAsCommand (VireoApp.swift) — export the open message as .eml.
                ShortcutEntry(action: "Save message as .eml", keys: "⇧⌘S"),
                // PrintCommand (VireoApp.swift).
                ShortcutEntry(action: "Print message", keys: "⌘P"),
                // SearchBarView.searchOptionsMenu (its hidden stand-in button + the menu item).
                ShortcutEntry(action: "Browse search filters", keys: "⇧⌘F"),
                // SettingsMenuCommand (VireoApp.swift).
                ShortcutEntry(action: "Settings", keys: "⌘,"),
                // KeyboardShortcutsCommand (VireoApp.swift) — this window.
                ShortcutEntry(action: "Keyboard shortcuts", keys: "⌘/"),
            ]),
    ]
}

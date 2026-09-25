import AppKit

/// Which undo ⌘Z (and ⇧⌘Z) drives: a text editor's own, or the mailbox op
/// stack (`AppState.undo`).
///
/// Only a focused TEXT EDITOR gets its undo manager. Asking any first
/// responder for `undoManager` was the bug: a table, web view or the window
/// itself answers with the WINDOW's shared manager, which still holds typing
/// from editors that have since closed — the compose panel, the search field.
/// `canUndo` was true, so ⌘Z undid invisible typing in a view no longer on
/// screen and never reached the mailbox stack: three accidental deletes and a
/// spam, and ⌘Z "did nothing" however many times it was pressed (owner,
/// 2026-09-25).
enum UndoRouting {
    /// The editor undo manager ⌘Z should use, or nil to undo the last
    /// mailbox op instead.
    @MainActor
    static func editorUndoManager(for responder: NSResponder?) -> UndoManager? {
        guard let editor = responder as? NSTextView, editor.isEditable,
              let manager = editor.undoManager else { return nil }
        return manager
    }
}

import XCTest
import AppKit
@testable import Vireo

/// ⌘Z routing (UndoRouting): typing left on the window's shared undo manager
/// by an editor that has since closed must never swallow the mailbox undo.
@MainActor
final class UndoRoutingTests: XCTestCase {

    private func makeWindow() -> NSWindow {
        NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                 styleMask: [.titled], backing: .buffered, defer: false)
    }

    /// Type into an editor, then take it off screen — the draft closing.
    private func leaveStaleTyping(in window: NSWindow) {
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        editor.allowsUndo = true
        window.contentView?.addSubview(editor)
        window.makeFirstResponder(editor)
        editor.insertText("Hey Ethan", replacementRange: NSRange(location: NSNotFound, length: 0))
        editor.breakUndoCoalescing()
        editor.removeFromSuperview()
    }

    func test_staleTypingDoesNotCaptureUndoOnceTheEditorIsGone() {
        let window = makeWindow()
        leaveStaleTyping(in: window)
        let list = NSTableView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        window.contentView?.addSubview(list)
        window.makeFirstResponder(list)

        XCTAssertTrue(window.undoManager?.canUndo ?? false, "precondition: the window still holds the typing")
        XCTAssertNil(UndoRouting.editorUndoManager(for: window.firstResponder),
                     "⌘Z over the list must undo the mailbox op, not invisible typing")
    }

    func test_windowItselfAsFirstResponderRoutesToMailbox() {
        let window = makeWindow()
        leaveStaleTyping(in: window)
        window.makeFirstResponder(nil)
        XCTAssertNil(UndoRouting.editorUndoManager(for: window.firstResponder))
    }

    func test_aFocusedEditorKeepsItsOwnUndo() {
        let window = makeWindow()
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        editor.allowsUndo = true
        window.contentView?.addSubview(editor)
        window.makeFirstResponder(editor)
        XCTAssertNotNil(UndoRouting.editorUndoManager(for: window.firstResponder),
                        "typing in the composer or search field still undoes typing")
    }

    func test_aReadOnlyTextViewIsNotAnEditor() {
        let window = makeWindow()
        let label = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        label.isEditable = false
        window.contentView?.addSubview(label)
        window.makeFirstResponder(label)
        XCTAssertNil(UndoRouting.editorUndoManager(for: window.firstResponder),
                     "selecting text in a read-only view must not steal ⌘Z from the mailbox")
    }
}

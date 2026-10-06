import SwiftUI
import AppKit

/// Edit ▸ Undo/Redo — the Undo title names the top mailbox op ("Undo Delete")
/// and enable/disable follows the stack, so this view observes UndoModel.
struct UndoRedoCommands: View {
    @ObservedObject var state: AppState
    @ObservedObject var undoModel: UndoModel
    // Observed directly — AppState's `composeDraft` forwarder is non-published
    // (see ComposeModel), so reading it via `state` here would never re-render.
    @ObservedObject var compose: ComposeModel
    var body: some View {
        Button(compose.composeDraft == nil && !state.queryWorkbenchActive
               ? (state.canUndoSend ? "Undo Send"
                  : undoModel.stack.last.map { "Undo \($0.menuName)" } ?? "Undo")
               : "Undo") {
            // Only a FOCUSED editor's undo — the window's shared manager keeps
            // typing from editors that have closed (UndoRouting).
            if let um = UndoRouting.editorUndoManager(for: NSApplication.shared.keyWindow?.firstResponder),
               um.canUndo {
                um.undo()          // e.g. typing in the rich editor / workbench
            } else {
                state.undo()       // reversible mailbox op
            }
        }
        .keyboardShortcut("z", modifiers: .command)
        .disabled(compose.composeDraft == nil && !state.queryWorkbenchActive
                  && !state.canUndo)

        Button("Redo") {
            UndoRouting.editorUndoManager(for: NSApplication.shared.keyWindow?.firstResponder)?.redo()
        }
        .keyboardShortcut("z", modifiers: [.command, .shift])
        // Mailbox ops have no redo; text editors do.
        .disabled(compose.composeDraft == nil && !state.queryWorkbenchActive)
    }
}

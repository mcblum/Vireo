import SwiftUI
import AppKit

/// Edit ▸ Paste without Formatting (⇧⌘V) / Remove Formatting (⌘\) — the
/// rich-text editor's plain-text verbs (PlainFormatting). Sent down the
/// responder chain, so they act on whichever `PMDropTextView` has focus — the
/// composer (panel or pop-out) or the Settings signature/template editors —
/// and are enabled exactly while one does (PlainTextFocus; #10: gating on an
/// open draft greyed them out in Settings). ⌥⇧⌘V stays the system's Paste and
/// Match Style.
struct PlainTextCommands: View {
    @ObservedObject private var focus = PlainTextFocus.shared
    var body: some View {
        Button("Paste without Formatting") {
            NSApp.sendAction(#selector(PMDropTextView.pasteWithoutFormatting(_:)), to: nil, from: nil)
        }
        .keyboardShortcut("v", modifiers: [.command, .shift])
        .disabled(!focus.isEditorFocused)
        Button("Remove Formatting") {
            NSApp.sendAction(#selector(PMDropTextView.removeFormatting(_:)), to: nil, from: nil)
        }
        .keyboardShortcut("\\", modifiers: .command)
        .disabled(!focus.isEditorFocused)
    }
}

import SwiftUI

/// Edit ▸ Find ▸ Find… (⌘F) — opens the reader's find-in-message bar for the
/// MAIN window's open conversation (the Message-menu convention). Enabled only
/// with a message open and compose down (the compose panel snapshot-swaps the
/// reader's web view — see PMWebView.setCoveredByOverlay — so there's nothing
/// live to search underneath it). Next/Previous mirror the bar's Enter/⇧Enter.
struct FindMenuCommands: View {
    @ObservedObject var state: AppState
    @ObservedObject var selection: SelectionModel
    @ObservedObject var find: ReaderFindModel
    // Observed directly — AppState's `composeDraft` forwarder is non-published.
    @ObservedObject var compose: ComposeModel
    var body: some View {
        Menu("Find") {
            Button("Find…") { find.activate() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(selection.selectedMessageID == nil || compose.composeDraft != nil)
            Button("Find Next") { find.findNext() }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(!find.isVisible || find.query.isEmpty)
            Button("Find Previous") { find.findPrevious() }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!find.isVisible || find.query.isEmpty)
        }
    }
}

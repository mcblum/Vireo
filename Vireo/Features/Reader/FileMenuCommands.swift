import SwiftUI

/// File ▸ Save As… — enabled only with a selected conversation.
struct SaveAsCommand: View {
    @ObservedObject var state: AppState
    @ObservedObject var selection: SelectionModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        // File ▸ Open in New Window — the row context menu's verb, from the
        // menu bar (menu-bar parity 2026-08-21: every command reachable
        // without a right-click). The selection id IS the row's top message.
        Button("Open in New Window") {
            if let id = selection.selectedMessageID {
                openWindow(id: "message", value: MessageWindowRequest(messageID: id))
            }
        }
        .disabled(selection.selectedMessageID == nil)
        Divider()
        Button("Save As…") { state.exportSelectedMessage() }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(selection.selectedMessageID == nil)
    }
}

/// File ▸ Print… — enabled only with a selected conversation.
struct PrintCommand: View {
    @ObservedObject var selection: SelectionModel
    var body: some View {
        Button("Print…") { MessagePrinter.printCurrentMessage() }
            .keyboardShortcut("p", modifiers: .command)
            .disabled(selection.selectedMessageID == nil)
    }
}

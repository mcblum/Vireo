import SwiftUI

/// Edit ▸ Keyboard Shortcuts… → opens the reference window (see ShortcutsView /
/// ShortcutCatalog). ⌘/ is the de-facto shortcut-help key (Slack, Notion, and
/// friends) and was free here; the compose editor doesn't consume ⌘/, so the
/// menu equivalent fires everywhere.
struct KeyboardShortcutsCommand: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Keyboard Shortcuts…") { openWindow(id: "shortcuts") }
            .keyboardShortcut("/", modifiers: .command)
    }
}

import SwiftUI

/// File ▸ Sync Now — `refreshMail()`, disabled while a sync runs. Its own view
/// observing SyncEngine so the title/enable state stay live without the App
/// body re-evaluating per sync tick. Wording: `SyncControlCopy`.
struct SyncNowCommand: View {
    let state: AppState
    @ObservedObject var syncEngine: SyncEngine
    var body: some View {
        Button(SyncControlCopy.menuTitle(syncEngine.status)) { state.refreshMail() }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(!SyncControlCopy.isEnabled(syncEngine.status))
    }
}

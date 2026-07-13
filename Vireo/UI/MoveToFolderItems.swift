import SwiftUI

/// The destination list for a "Move to Folder" menu. Embed it inside a `Menu`
/// (a context-menu submenu, or a toolbar menu) and it renders the folders to
/// move the selection into, calling `onMove` with the chosen destination.
///
/// With a single account the folders are listed flat; with several, each
/// account gets its own submenu (the move is scoped to that account's mail).
/// Trash is omitted — it has a dedicated Trash action that also marks the mail
/// deleted, so routing through here would leave the local state inconsistent.
struct MoveToFolderItems: View {
    @EnvironmentObject var folderStore: FolderStore
    // Passed explicitly (not via @EnvironmentObject): SwiftUI does not reliably
    // propagate the environment into `.contextMenu` content, which would leave
    // this submenu empty or crash when opened from the message-list right-click.
    let state: AppState
    let onMove: (MailFolder) -> Void

    var body: some View {
        if state.accounts.count <= 1 {
            items(for: state.accounts.first)
        } else {
            ForEach(state.accounts) { account in
                Menu(account.displayName) { items(for: account) }
            }
        }
    }

    @ViewBuilder private func items(for account: Account?) -> some View {
        if let account {
            let folders = state.menuFolders(accountID: account.id).filter { $0.common != .trash }
            if folders.isEmpty {
                Button("No folders") {}.disabled(true)
            } else {
                ForEach(folders) { folder in
                    Button { onMove(folder) } label: { Label(folder.display, systemImage: folder.icon) }
                }
            }
        } else {
            Button("No folders") {}.disabled(true)
        }
    }
}

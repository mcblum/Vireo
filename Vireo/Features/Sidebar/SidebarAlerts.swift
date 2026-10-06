import SwiftUI

/// A folder + its message count, captured when a destructive folder action is
/// invoked so the confirmation alert can name the folder and the count.
/// Destructive-confirm wording for a folder, kept pure and out of the view so
/// the subfolder clause is unit-testable. That clause is the point: IMAP DELETE
/// takes the whole subtree, so a confirm naming only this folder's own mail
/// would understate what is about to be destroyed.
enum SidebarDeleteCopy {
    static func deleteMessage(count: Int, subfolders: Int) -> String {
        let mail = "\(count) message\(count == 1 ? "" : "s")"
        let subs = subfolders == 0 ? ""
            : ", its \(subfolders) subfolder\(subfolders == 1 ? "" : "s") and everything in them,"
        return "This removes the folder\(subs) and its \(mail) from the server and this Mac. This can't be undone."
    }
}

struct FolderConfirm: Identifiable {
    let folder: MailFolder
    let count: Int
    /// Subfolders that go with it (Delete only — IMAP DELETE and the local
    /// removeItem both take the subtree, so the confirm has to say so).
    var subfolders: Int = 0
    var id: String { folder.id }
}

/// The rename / empty / delete confirmation alerts for a folder, factored out of
/// `SidebarView.body` to keep that view's modifier chain type-checkable.
/// The rename / delete confirmations for a saved search, bundled in one modifier
/// (the sidebar body's alert chain is at the SwiftUI type-checker's limit).
struct SavedSearchAlerts: ViewModifier {
    let state: AppState
    @Binding var renamingSearch: String?
    @Binding var searchRenameText: String
    @Binding var deletingSearch: String?

    func body(content: Content) -> some View {
        content
            .alert("Rename Nest", isPresented: Binding(
                get: { renamingSearch != nil },
                set: { if !$0 { renamingSearch = nil; searchRenameText = "" } }
            )) {
                TextField("Name", text: $searchRenameText)
                Button("Rename") {
                    if let name = renamingSearch { state.renameSavedSearch(name, to: searchRenameText) }
                    renamingSearch = nil; searchRenameText = ""
                }
                Button("Cancel", role: .cancel) { renamingSearch = nil; searchRenameText = "" }
            }
            .alert("Delete \u{201C}\(deletingSearch ?? "")\u{201D}?", isPresented: Binding(
                get: { deletingSearch != nil },
                set: { if !$0 { deletingSearch = nil } }
            )) {
                Button("Delete", role: .destructive) {
                    if let name = deletingSearch { state.deleteSavedSearch(name) }
                    deletingSearch = nil
                }
                Button("Cancel", role: .cancel) { deletingSearch = nil }
            } message: { Text("Only the nest is removed; the mail isn't affected.") }
    }
}

/// "Clear Fallen…" (BACKUPS.md §2.3's bulk escape hatch) — its own tiny
/// modifier rather than one more chained `.alert` on `core` (the SidebarView
/// lesson: that chain is already at the type-checker's limit).
struct ClearFallenConfirm: ViewModifier {
    @Binding var clearing: Bool
    let clear: () -> Void

    func body(content: Content) -> some View {
        content.alert("Clear Fallen?", isPresented: $clearing) {
            Button("Delete Forever", role: .destructive) { clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Permanently deletes every message in Fallen — their vault copies are removed too. This can't be undone.")
        }
    }
}

struct FolderActionAlerts: ViewModifier {
    let state: AppState
    @Binding var renamingFolder: MailFolder?
    @Binding var folderRenameText: String
    @Binding var emptyTarget: FolderConfirm?
    @Binding var deleteTarget: FolderConfirm?

    func body(content: Content) -> some View {
        content
            .alert("Rename Folder", isPresented: Binding(
                get: { renamingFolder != nil },
                set: { if !$0 { renamingFolder = nil; folderRenameText = "" } }
            )) {
                TextField("Folder name", text: $folderRenameText)
                Button("Rename") {
                    if let f = renamingFolder { state.renameFolder(f, to: folderRenameText) }
                    renamingFolder = nil; folderRenameText = ""
                }
                Button("Cancel", role: .cancel) { renamingFolder = nil; folderRenameText = "" }
            } message: { Text("Renames the folder on the server and this Mac on the next sync.") }
            .alert("Empty “\(emptyTarget?.folder.display ?? "")”?", isPresented: Binding(
                get: { emptyTarget != nil },
                set: { if !$0 { emptyTarget = nil } }
            )) {
                Button("Empty Folder", role: .destructive) {
                    if let t = emptyTarget { state.emptyFolder(t.folder) }
                    emptyTarget = nil
                }
                Button("Cancel", role: .cancel) { emptyTarget = nil }
            } message: {
                Text("This permanently deletes \(emptyTarget?.count ?? 0) message\(emptyTarget?.count == 1 ? "" : "s") in this folder. This can't be undone.")
            }
            .alert("Delete “\(deleteTarget?.folder.display ?? "")”?", isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            )) {
                Button("Delete Folder", role: .destructive) {
                    if let t = deleteTarget { state.deleteFolder(t.folder) }
                    deleteTarget = nil
                }
                Button("Cancel", role: .cancel) { deleteTarget = nil }
            } message: {
                // The subfolder clause is the point: DELETE takes the whole
                // subtree server-side, so a confirm that named only this
                // folder's own mail would understate what is about to go.
                Text(SidebarDeleteCopy.deleteMessage(count: deleteTarget?.count ?? 0,
                                                     subfolders: deleteTarget?.subfolders ?? 0))
            }
    }
}

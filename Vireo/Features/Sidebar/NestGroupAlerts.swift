import SwiftUI

/// The Nest-group alerts (rename / delete-confirm / new-group prompt), bundled
/// in one ViewModifier on their own view node: the NESTS header already hosts
/// the nest rename/delete pair (one presenter per node, CLAUDE.md #8), and
/// SidebarView's body chain is at the type-checker's limit (its standing
/// lesson) — so this lives here, attached to the section's content node.
struct NestGroupAlerts: ViewModifier {
    let state: AppState
    @Binding var renamingGroup: String?
    @Binding var renameText: String
    @Binding var deletingGroup: String?
    /// The nest that asked for "New Group…" — on Create the group is made and
    /// the nest moves into it (the pendingNewGroupAccount pattern).
    @Binding var pendingNewGroupNest: String?
    @Binding var newGroupName: String
    /// Expands a freshly created group so the moved nest is visible.
    let expand: (String) -> Void

    func body(content: Content) -> some View {
        content
            .alert("Rename Group", isPresented: Binding(
                get: { renamingGroup != nil },
                set: { if !$0 { renamingGroup = nil; renameText = "" } }
            )) {
                TextField("Name", text: $renameText)
                Button("Rename") {
                    if let old = renamingGroup { state.renameNestGroup(old, to: renameText) }
                    renamingGroup = nil; renameText = ""
                }
                Button("Cancel", role: .cancel) { renamingGroup = nil; renameText = "" }
            }
            .alert("Delete group \u{201C}\(deletingGroup ?? "")\u{201D}?", isPresented: Binding(
                get: { deletingGroup != nil },
                set: { if !$0 { deletingGroup = nil } }
            )) {
                Button("Delete", role: .destructive) {
                    if let name = deletingGroup { state.deleteNestGroup(name) }
                    deletingGroup = nil
                }
                Button("Cancel", role: .cancel) { deletingGroup = nil }
            } message: {
                Text("Member nests move back to the top level; the nests and the mail aren't affected.")
            }
            .alert("New Group", isPresented: Binding(
                get: { pendingNewGroupNest != nil },
                set: { if !$0 { pendingNewGroupNest = nil; newGroupName = "" } }
            )) {
                TextField("Group name", text: $newGroupName)
                Button("Create") {
                    let trimmed = newGroupName.trimmingCharacters(in: .whitespaces)
                    if let nest = pendingNewGroupNest, state.createNestGroup(named: trimmed) {
                        state.moveSavedSearch(named: nest, toGroup: trimmed)
                        expand(trimmed)
                    }
                    pendingNewGroupNest = nil; newGroupName = ""
                }
                Button("Cancel", role: .cancel) { pendingNewGroupNest = nil; newGroupName = "" }
            } message: { Text("Name a new group for this nest.") }
    }
}

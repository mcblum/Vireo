import SwiftUI

/// The "Discard this draft?" confirmation — ONE copy shared by every surface
/// that offers Discard Draft (the reader toolbar and Delete key, the web-view
/// body menu, the conversation block menu, the message list's menus and
/// Delete key). Destructive actions always confirm (DESIGN.md).
///
/// Item-based so each surface carries a single dialog for all of its discard
/// paths, on its own node (one alert-family modifier per node — macOS silently
/// drops extras). Generic over the payload the surface acts on (a
/// ParsedMessage in the reader, a thread-or-message target in the list).
struct DraftDiscardConfirm<Item>: ViewModifier {
    @Binding var item: Item?
    let discard: (Item) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Discard this draft?",
            isPresented: Binding(get: { item != nil },
                                 set: { if !$0 { item = nil } }),
            titleVisibility: .visible
        ) {
            Button("Discard Draft", role: .destructive) {
                if let item { discard(item) }
                item = nil
            }
            Button("Keep Draft", role: .cancel) { item = nil }
        } message: {
            Text("The draft will be deleted from the Drafts folder. This can't be undone.")
        }
    }
}

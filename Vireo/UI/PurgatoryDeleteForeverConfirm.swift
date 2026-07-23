import SwiftUI

/// The "Delete Forever" confirmation for Purgatory's escape hatch (BACKUPS.md
/// §2.3) — ONE copy shared by every surface that offers it (the list's
/// context menu, the reader's message-scoped menu, the reader toolbar),
/// mirroring `DraftDiscardConfirm`'s item-based, one-alert-per-node shape.
/// There is no live server copy behind a vault-only message, so this is
/// permanent — always confirm (DESIGN.md), never a silent delete.
///
/// Generic over the payload the surface acts on (a `[ThreadSummary]` from the
/// list's batched selector, a bare `[String]` of message-ids from the
/// message-scoped surfaces) — `count` reads whichever shape it is.
struct PurgatoryDeleteForeverConfirm<Item>: ViewModifier {
    @Binding var item: Item?
    let count: (Item) -> Int
    let deleteForever: (Item) -> Void

    func body(content: Content) -> some View {
        let n = item.map(count) ?? 1
        content.alert(n > 1 ? "Delete \(n) Messages Forever?" : "Delete Forever?",
                      isPresented: Binding(get: { item != nil },
                                          set: { if !$0 { item = nil } })) {
            Button(n > 1 ? "Delete \(n) Forever" : "Delete Forever", role: .destructive) {
                if let item { deleteForever(item) }
                item = nil
            }
            Button("Cancel", role: .cancel) { item = nil }
        } message: {
            Text("There is no copy on the server to restore from — the vault copy is removed too. This can't be undone.")
        }
    }
}

import SwiftUI

/// Empties the window toolbar while a draft is up (#29 split out of
/// `SidebarView`'s body): the ONLY sidebar reader of `ComposeModel`, so a
/// compose open/close re-renders this zero-size node, not the column.
/// Observes ComposeModel directly — AppState's `composeDraft` forwarder is
/// non-published (see ComposeModel).
struct SidebarComposeToolbarHider: View {
    @EnvironmentObject var compose: ComposeModel

    var body: some View {
        WindowToolbarItemHider(hidden: compose.composeDraft != nil)
            .frame(width: 0, height: 0)
    }
}

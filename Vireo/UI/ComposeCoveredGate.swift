import SwiftUI

/// Kills hover + clicks in a column the compose slab covers.
///
/// The compose panel is a window-wide overlay, but SwiftUI `.onHover` fires for
/// OVERLAPPED views too (overlays occlude clicks, not hover), so covered chrome
/// kept pushing its hand/I-beam cursors from under the slab. The off-switch is
/// hit-testability — and it must be applied INSIDE each column's content, never
/// on the split view as a whole: on macOS 26 the window toolbar is built from
/// items contributed by that subtree (the sidebar toggle, the list column's
/// narrow-mode strip), and toolbar items from a hit-test-dead tree get dropped,
/// which collapses the unified titlebar — the whole UI slid up 52pt under the
/// traffic lights whenever compose opened.
///
/// A ViewModifier (not an inline `.allowsHitTesting`) so the long body chains
/// that host it stay inside the type-checker's budget.
struct ComposeCoveredGate: ViewModifier {
    // Observes ComposeModel directly (not AppState's non-published forwarder)
    // so the gate actually reacts when compose opens/closes — see ComposeModel.
    @EnvironmentObject private var compose: ComposeModel
    func body(content: Content) -> some View {
        content.allowsHitTesting(compose.composeDraft == nil)
    }
}

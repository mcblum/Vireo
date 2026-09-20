import SwiftUI
import AppKit

/// Empties the window's toolbar — without hiding it — while the compose panel
/// is up, so the app's own chrome (Refresh, Compose) stops floating directly
/// above the panel.
///
/// Hides the item VIEWS rather than the toolbar itself, and that distinction is
/// the whole point. `toolbar.isVisible = false` takes the toolbar's row out of
/// the titlebar, the titlebar shrinks, and every column absorbs the change
/// differently — measured at the time, the sidebar moved up 10pt and the
/// message list 20pt, so the band visibly resized (owner report, 2026-09-18).
/// Hiding the item views leaves the row, the titlebar height, and therefore the
/// whole window's geometry untouched; a hidden NSView simply doesn't draw.
///
/// This does NOT try to free the clicks in that band — a visible toolbar still
/// hit-tests across its width, whatever its items are doing. The compose panel
/// stays clear of the band instead, by not ignoring the top safe area (see
/// `composePanel` in VireoApp).
///
/// **The sidebar toggle belongs to this mechanism too — do not remove it
/// separately.** 0.0.80 also passed `composeIsUp` to
/// `.toolbar(removing: .sidebarToggle)`, on the belief that the toggle rode the
/// titlebar outside the window toolbar. It does not: it is an ordinary
/// `NSToolbarItem` (`com.apple.SwiftUI.navigationSplitView.toggleSidebar`) and
/// it has a view, so the loop below already hides it. Removing it was the
/// geometry change this type exists to avoid — measured on a window whose
/// toolbar held only that toggle plus flexible space and a separator, the band
/// went 52pt → 32pt the moment it left, i.e. the titlebar shrank by 20pt when a
/// draft opened (owner report, 2026-09-18, the second run at this bug).
struct WindowToolbarItemHider: NSViewRepresentable {
    /// True while the compose panel owns the window.
    var hidden: Bool

    final class Coordinator { var applied: Bool? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let v = NSView(frame: .zero)
        sync(v, context.coordinator)
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        sync(nsView, context.coordinator)
    }

    private func sync(_ view: NSView, _ coord: Coordinator) {
        let want = hidden
        guard coord.applied != want else { return }
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            for item in window.toolbar?.items ?? [] {
                item.view?.isHidden = want
            }
            coord.applied = want
        }
    }
}

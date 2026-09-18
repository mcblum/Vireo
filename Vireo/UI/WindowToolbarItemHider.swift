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

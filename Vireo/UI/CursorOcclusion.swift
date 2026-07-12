import AppKit

/// AppKit tracking areas and cursor rects fire GEOMETRICALLY — they ignore
/// whatever is drawn on top of the view that owns them. So any NSView that
/// drives the pointer cursor from hover (the reader web view, the hosted
/// message-list rows) keeps asserting its content's cursor from UNDER a SwiftUI
/// overlay like the compose panel, and the pointer mirrors covered content.
///
/// Hit-testing, by contrast, DOES respect overlays: NSHostingView resolves
/// SwiftUI z-order, so a click on the panel never reaches the views beneath.
/// Cursor-driving views therefore gate their hover handling on the same oracle
/// that already governs clicks — hover belongs to whoever would get the click.
extension NSView {
    /// True when this view (or a descendant) is what the pointer at
    /// `locationInWindow` is actually over — i.e. nothing covers it there.
    /// False with no window, or whenever an overlay would win the click.
    func isPointerTarget(at locationInWindow: NSPoint) -> Bool {
        guard let content = window?.contentView else { return false }
        return content.hitTest(locationInWindow)?.isDescendant(of: self) == true
    }
}

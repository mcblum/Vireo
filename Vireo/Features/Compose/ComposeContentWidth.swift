import Foundation
import CoreGraphics

/// The composer's readable-width cap, pure so tests pin it (the
/// `ComposeOriginalPaneLayout` precedent). Design review, 0.0.76: a fully
/// maximized compose panel (up to ~880pt, `ComposeOriginalPaneLayout.classicPanelWidth`)
/// let a body paragraph run edge to edge — well past a comfortable line
/// length. The fix caps and CENTERS the recipient/subject fields and the
/// editor body at `Theme.composeContentMaxWidth`; it is a ceiling, never a
/// floor, so a narrower surface (the 560pt editor floor, a small pop-out)
/// still gets the whole thing with no centering inset. Chrome that isn't
/// prose — the top bar, format bar, attachment/metadata bands, and the
/// footer — stays full width on purpose: those are controls, not a line of
/// text a reader's eye has to track across.
enum ComposeContentWidthLayout {
    /// The content column's width for a surface `available` points wide —
    /// never wider than the cap, never wider than what's actually there.
    static func contentWidth(available: CGFloat) -> CGFloat {
        min(available, Theme.composeContentMaxWidth)
    }

    /// Leading/trailing inset to CENTER `contentWidth` inside `available`.
    /// Zero once the surface is at or under the cap — nothing to center.
    static func centeringInset(available: CGFloat) -> CGFloat {
        max(0, (available - contentWidth(available: available)) / 2)
    }
}

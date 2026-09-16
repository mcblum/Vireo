import Foundation
import CoreGraphics

/// The composer's readable-width cap, pure so tests pin it (the
/// `ComposeOriginalPaneLayout` precedent). Design review, 0.0.76: a fully
/// maximized compose panel (up to ~880pt, `ComposeOriginalPaneLayout.classicPanelWidth`)
/// let a body paragraph run edge to edge — well past a comfortable line
/// length. So the EDITOR BODY is capped at `Theme.composeContentMaxWidth`,
/// as a ceiling and never a floor: a narrower surface (the 560pt editor
/// floor, a small pop-out) still gets the whole thing with no gutter at all.
///
/// The capped column is LEFT-ALIGNED, never centered (owner ruling,
/// 2026-09-16 — 0.0.76 shipped it centered and it read wrong). Centering
/// floats the text away from the leading edge that every full-width band
/// above and below it still uses, so one panel shows two different left
/// margins. Flush left gives the composer one edge; all the slack goes to the
/// trailing gutter.
///
/// **Nothing else is capped.** 0.0.76 also put the header fields (To/Cc/Bcc/
/// Subject) under this cap; that was reverted in the same ruling. A reading
/// measure is for prose a reader's eye tracks across — these are fields.
/// Recipients WRAP, so a long To list wants every point the panel has instead
/// of stacking into extra rows beside empty space. Capping them also capped
/// the rules between rows, which then failed to meet the full-width chrome
/// divider below Subject. The top bar, format bar, attachment/metadata bands
/// and footer were never capped, for the same reason: controls, not prose.
enum ComposeContentWidthLayout {
    /// The body column's width for a surface `available` points wide —
    /// never wider than the cap, never wider than what's actually there.
    static func contentWidth(available: CGFloat) -> CGFloat {
        min(available, Theme.composeContentMaxWidth)
    }

    /// Empty space left over to the RIGHT of the column once it sits flush
    /// left. Zero while the surface is at or under the cap — the column takes
    /// the whole width and there is no gutter to leave.
    static func trailingGutter(available: CGFloat) -> CGFloat {
        max(0, available - contentWidth(available: available))
    }

    /// The column's leading inset: always zero. Named so the intent survives
    /// contact with a future "just center it" edit — the alignment is the
    /// ruling, not an accident of which `.frame` overload got used.
    static let leadingInset: CGFloat = 0
}

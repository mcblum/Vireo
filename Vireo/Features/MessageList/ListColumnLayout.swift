import Foundation

/// Pure width → layout decisions for the message-list column, so the header can
/// adapt to narrow columns (13"-class displays) deterministically and testably.
///
/// One threshold for the whole column family: below it the search bar folds its
/// auxiliary buttons ({} raw-query toggle, save-nest menu, browse-filters) into a
/// single overflow menu and the quick-filter pills render icon-only. Sized so the
/// FULL layout only renders when it actually fits: the labeled pill row + sort
/// toggle need ~420pt, and the expanded search bar (field at its 140pt floor +
/// three 22pt buttons + the refresh/summarize/compose siblings) ~400pt.
enum ListColumnLayout {
    /// Column width below which the list header renders its compact layout.
    static let compactWidth: CGFloat = 440

    /// The search field compresses with the column, but never below a usable
    /// typing width.
    static let searchFieldMinWidth: CGFloat = 140

    /// True when the header should fold to its compact layout. Unmeasured (≤0)
    /// widths report the full layout so the first render never flashes compact.
    static func isCompact(width: CGFloat) -> Bool {
        width > 0 && width < compactWidth
    }

    /// Column width below which even the compact single-row header can't fit —
    /// the search field at its 140pt floor plus the refresh/summarize/compose
    /// buttons bled off the edge at the 320pt column minimum. Below this the
    /// header goes TWO rows: search bar on top, action buttons underneath.
    static let twoRowWidth: CGFloat = 390

    /// True when the header should stack into its two-row layout. Same
    /// unmeasured-width guard as `isCompact`.
    static func isTwoRow(width: CGFloat) -> Bool {
        width > 0 && width < twoRowWidth
    }
}

import Foundation

/// Pure width → layout decisions for the message-list column, so the header can
/// adapt to narrow columns (13"-class displays) deterministically and testably.
///
/// One threshold for the whole column family: below it the header's View menu
/// chip drops its words to icon + active-filter count, so the search field
/// keeps its floor. (Until 2026-10-02 this also folded three search-field
/// buttons into an overflow menu and made the filter pills icon-only; the
/// field now has one options menu at every width and the pills are gone.)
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
    /// the search field at its 140pt floor (~206pt with its chrome) plus the
    /// View chip (icon-only, ~50) + its ✕ while filters are on, sync and
    /// compose (each `Theme.headerControlHeight`) and the gaps come to ~395pt.
    /// Below this the header goes TWO rows: the search bar in the header, the
    /// View chip / sync / compose up in the titlebar strip. 390 → 410 when
    /// the sync button came back (2026-10-02).
    static let twoRowWidth: CGFloat = 410

    /// True when the header should stack into its two-row layout. Same
    /// unmeasured-width guard as `isCompact`.
    static func isTwoRow(width: CGFloat) -> Bool {
        width > 0 && width < twoRowWidth
    }
}

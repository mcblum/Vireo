import Foundation

/// What the message list's View menu chip says (2026-10-02, "reduce toolbar
/// competition"). The four filter pills and the sort arrow folded into ONE
/// labeled `MenuChip`; with the pills gone, the chip itself has to say —
/// unmistakably — when a filter is narrowing the list. Pure so the wording
/// is pinned by tests, not by eyeballing screenshots.
///
/// Filters only drive the ACTIVE (accent) state. A non-default sort isn't a
/// filter — nothing is hidden — so it never turns the chip accent, but an
/// otherwise idle chip names it ("Oldest First") so the order isn't a secret
/// now that the arrow is gone.
enum ListViewMenuSummary {
    /// The chip's title when nothing is filtered and the sort is the default.
    static let idleTitle = "View"

    /// More active filters than this collapse to a count ("3 Filters") so the
    /// chip never crowds the search field.
    static let maxNamedFilters = 2

    /// Accent-filled when any filter narrows the list.
    static func isActive(filters: Set<ListFilter>) -> Bool { !filters.isEmpty }

    /// "View" · "Oldest First" · "Unread" · "Unread · Flagged" ·
    /// "Attachments · Multi-message" · "3 Filters".
    /// Names follow `ListFilter.allCases` order, never set order, so the
    /// title doesn't shuffle between renders.
    static func title(filters: Set<ListFilter>, newestFirst: Bool) -> String {
        let names = orderedNames(filters, \.chipName)
        if names.isEmpty { return newestFirst ? idleTitle : "Oldest First" }
        if names.count > maxNamedFilters { return "\(names.count) Filters" }
        return names.joined(separator: " · ")
    }

    /// The narrow-column variant (`ListColumnLayout.isCompact`, single-row
    /// header): the full names don't fit beside a search field at its floor,
    /// so the chip drops to its icon, plus the COUNT while filters are on —
    /// still accent, still unmistakable; the tooltip carries the names.
    static func compactTitle(filters: Set<ListFilter>) -> String {
        filters.isEmpty ? "" : "\(filters.count)"
    }

    /// Tooltip / accessibility description: the full filter list even when
    /// the title collapsed to a count.
    static func help(filters: Set<ListFilter>, newestFirst: Bool) -> String {
        let sort = newestFirst ? "newest first" : "oldest first"
        let names = orderedNames(filters, \.title)
        guard !names.isEmpty else { return "Filter and sort this list (sorted \(sort))" }
        return "Showing only \(names.joined(separator: " + ")) · sorted \(sort)"
    }

    /// The chip title uses `chipName` ("Multi-message"); the tooltip spells
    /// out `title` ("Multiple-message threads").
    private static func orderedNames(_ filters: Set<ListFilter>,
                                     _ name: KeyPath<ListFilter, String>) -> [String] {
        ListFilter.allCases.filter(filters.contains).map { $0[keyPath: name] }
    }
}

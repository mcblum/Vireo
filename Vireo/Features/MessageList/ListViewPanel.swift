import Foundation

/// The message list's View panel (2026-10-02, owner review of the NSMenu it
/// replaced: mixed ✓/icon gutters, and checkmarks where the list itself uses a
/// leading selection bar). Pure: the rows, their active state and what a pick
/// does are pinned by ListViewPanelTests; `MenuPanel` only draws them.
///
/// - **Show Only** — Unread / Flagged / Attachments / Multiple-message
///   threads (`ListFilter.title`); each toggles.
///   The header's trailing "Clear Filters" appears only while a filter is on
///   (hidden, not disabled: a dead row is a keyboard stop that does nothing,
///   and the chip's own accent + ✕ already say "nothing is filtered" by their
///   absence). It lives in the header so it never shifts the rows under the
///   pointer as the first filter turns on.
/// - **Sort** — Newest First / Oldest First, exactly one active.
/// No sync row: the header's sync button (with its spinner) and File ▸ Sync
/// Now ⇧⌘N cover it.
enum ListViewPanel {
    enum Action: Equatable {
        case toggle(ListFilter)
        case sort(newestFirst: Bool)
        case clearFilters
    }

    static let clearID = "clear"
    static let newestID = "sort.newest"
    static let oldestID = "sort.oldest"
    static func filterID(_ f: ListFilter) -> String { "filter." + f.rawValue }

    static func sections(filters: Set<ListFilter>, newestFirst: Bool) -> [MenuPanelSection] {
        let clear = filters.isEmpty ? nil : MenuPanelItem(
            id: clearID, title: "Clear Filters", systemImage: "xmark",
            accessibilityID: "list.viewMenu.clearFilters")
        let filterRows = ListFilter.allCases.map { f in
            MenuPanelItem(id: filterID(f), title: f.title, systemImage: f.icon,
                          isActive: filters.contains(f),
                          accessibilityID: "list.viewMenu." + f.rawValue.lowercased())
        }
        let sortRows = [
            MenuPanelItem(id: newestID, title: "Newest First", systemImage: "arrow.down",
                          isActive: newestFirst, accessibilityID: "list.viewMenu.newestFirst"),
            MenuPanelItem(id: oldestID, title: "Oldest First", systemImage: "arrow.up",
                          isActive: !newestFirst, accessibilityID: "list.viewMenu.oldestFirst"),
        ]
        return [
            MenuPanelSection(id: "show", title: "Show Only", accessory: clear, items: filterRows),
            MenuPanelSection(id: "sort", title: "Sort", items: sortRows),
        ]
    }

    static func action(for id: String) -> Action? {
        switch id {
        case clearID:  return .clearFilters
        case newestID: return .sort(newestFirst: true)
        case oldestID: return .sort(newestFirst: false)
        default:
            return ListFilter.allCases.first { filterID($0) == id }.map(Action.toggle)
        }
    }

    /// The new (filters, sort) after `action` — a new value, never a mutation.
    static func apply(_ action: Action, filters: Set<ListFilter>,
                      newestFirst: Bool) -> (filters: Set<ListFilter>, newestFirst: Bool) {
        switch action {
        case .toggle(let f):
            return (filters.contains(f) ? filters.subtracting([f]) : filters.union([f]), newestFirst)
        case .sort(let n):
            return (filters, n)
        case .clearFilters:
            return ([], newestFirst)
        }
    }
}

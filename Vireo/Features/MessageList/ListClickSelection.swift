import Foundation

/// Pure click→selection arithmetic for the message list (plain / ⌘ / ⇧ clicks),
/// kept out of AppKit so the rules are test-pinned (ListClickSelectionTests).
///
/// The ANCHOR is the row of the last plain- or ⌘-click. A ⇧-click selects the
/// whole range anchor…clicked and leaves the anchor where it was — so successive
/// ⇧-clicks all range from the same point (Finder/Mail behavior: select 1,
/// ⇧-click 4 → 1–4, then ⇧-click 5 → 1–5, not 4–5). `NSTableView.selectedRow`
/// can't express this (it's just the last selected index), which is why the
/// anchor lives here.
enum ListClickSelection {
    struct Outcome: Equatable {
        var selected: IndexSet
        /// Where the NEXT ⇧-click ranges from.
        var anchor: Int
    }

    /// Whether the table must swallow this click before AppKit's native selection
    /// can re-apply it. Only ⌘/⇧ qualify: native selection INVERTS those (it
    /// toggles our just-added row back off, and re-ranges from its own anchor).
    /// A plain click must NOT be claimed — native agrees with us there (the one
    /// clicked row), and letting the event through is what starts NSTableView's
    /// mouse-tracking loop, i.e. drag-selecting a range by dragging across rows.
    static func claimsEvent(command: Bool, shift: Bool) -> Bool { command || shift }

    /// - Parameters:
    ///   - current: the table's selection at click time.
    ///   - anchor: the tracked anchor row, if it still exists (nil after the
    ///     anchored row left the list, or before any click).
    ///   - isSelectable: filters the ⇧-range to selectable rows (thread rows —
    ///     expanded sub-message rows inside the range must not select).
    static func resolve(click row: Int, command: Bool, shift: Bool,
                        current: IndexSet, anchor: Int?,
                        isSelectable: (Int) -> Bool = { _ in true }) -> Outcome {
        if command {
            var selected = current
            if selected.contains(row) { selected.remove(row) } else { selected.insert(row) }
            return Outcome(selected: selected, anchor: row)
        }
        if shift {
            // No anchor (programmatic selection, or first-ever click): fall back
            // to the top of the current selection so the visible range still
            // grows from what's highlighted; with nothing selected, ⇧ acts as a
            // plain click.
            guard let base = anchor ?? current.min() else {
                return Outcome(selected: IndexSet([row]), anchor: row)
            }
            let range = IndexSet((min(base, row)...max(base, row)).filter(isSelectable))
            return Outcome(selected: range, anchor: base)
        }
        return Outcome(selected: IndexSet([row]), anchor: row)
    }
}

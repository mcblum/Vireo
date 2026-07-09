import SwiftUI

/// The search editing core on LOCAL bindings — for editing a saved query
/// definition (a workflow's condition) anywhere outside the bar, with the
/// full vocabulary: the autocomplete dropdown with live result counts, the
/// browse-filters button, the before:/after: calendar, Enter/space chip
/// promotion, and the two-step backspace chip walk. All of that lives in
/// `SearchEditorCore` (shared with the search bar — one implementation of
/// the glue); this view is the pane-shaped chrome plus the local chip store.
struct SearchConditionEditor: View {
    @EnvironmentObject var state: AppState
    @Binding var chips: [SearchChip]
    @Binding var text: String
    @Binding var groupOps: [String: String]
    var placeholder = "from:*@school.org is:unread"

    @State private var armedChip: UUID?

    var body: some View {
        // Field ABOVE the chips, the search bar's own order (bar on top,
        // chip strip below).
        VStack(alignment: .leading, spacing: 6) {
            SearchEditorCore(
                text: $text,
                chips: chips,
                armedChip: $armedChip,
                placeholder: chips.isEmpty ? placeholder : "More terms…",
                addChip: addChip,
                removeChip: { chip in
                    chips.removeAll { $0.id == chip.id }
                    armedChip = nil
                },
                // Live counts evaluated against THIS definition (the staged
                // chips + typed head), not the global search — the number
                // answers "what would this workflow match".
                count: { chip in
                    await state.count(accepting: chip, chips: chips,
                                      text: text, groupOps: groupOps)
                }
            ) { editor in
                HStack(spacing: 6) {
                    editor.field
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: .infinity)
                    HoverIconButton(size: CGSize(width: 22, height: 22),
                                    action: editor.browseFilters) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                    .help("Browse filters")
                }
            }
            // The dropdown hangs below the field, floating over whatever the
            // pane puts underneath — the bar's own overlay discipline. The
            // HOST must not clip or restack it (no Form rows above; see
            // WorkflowsSettings' section cards).
            .zIndex(10)
            if !chips.isEmpty {
                WorkflowChipsStrip(chips: $chips, groupOps: $groupOps, armedID: armedChip)
            }
        }
        .zIndex(10)
    }

    /// Same merge rule as `AppState.addSearchChip`: an identical chip
    /// (field + case-insensitive value + polarity) never duplicates.
    private func addChip(_ chip: SearchChip) {
        if chips.contains(where: {
            $0.field == chip.field && $0.negated == chip.negated
                && $0.value.caseInsensitiveCompare(chip.value) == .orderedSame
        }) { return }
        chips.append(chip)
    }
}

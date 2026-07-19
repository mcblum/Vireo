import SwiftUI

/// Full-width chip band under the toolbar (the Datadog/Notion filter-bar
/// pattern): the active structured query gets its own row with room to WRAP, so
/// a complex smart-mailbox query never fights the text field for space.
///
/// Include-chips on the same field render as ONE bordered group — the field
/// label once, value pills inside, and a clickable and/or connector between
/// them (Notion's per-group operator). Excludes stay standalone red pills.
/// The ⌥-brace button melts everything into raw notmuch text for hand-editing.
struct SearchChipsStrip: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        // fitsWidth: this band is full-width by design, so a multi-chip field
        // group wider than the window wraps its pills instead of clipping.
        FlowLayout(spacing: 6, fitsWidth: true) {
            ForEach(includeGroups, id: \.field) { group in
                if group.chips.count == 1 {
                    chipView(group.chips[0], showField: true)
                } else {
                    fieldGroup(group)
                }
            }
            ForEach(excludes) { chip in
                chipView(chip, showField: true)
            }
            // Melt-to-raw lives in the search bar's {} button (mode toggle).
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Grouping

    private struct ChipGroup { let field: String; let chips: [SearchChip] }

    /// Non-negated chips grouped per field, first-seen order — mirrors exactly
    /// how `SearchSuggestionEngine.compile` combines them.
    private var includeGroups: [ChipGroup] {
        var order: [String] = []
        var byField: [String: [SearchChip]] = [:]
        for chip in state.searchChips where !chip.negated {
            if byField[chip.field] == nil { order.append(chip.field) }
            byField[chip.field, default: []].append(chip)
        }
        return order.map { ChipGroup(field: $0, chips: byField[$0]!) }
    }

    private var excludes: [SearchChip] {
        state.searchChips.filter(\.negated)
    }

    // MARK: - Pieces

    /// "from: [a] or [b]" — one bordered box per multi-chip field; the connector
    /// pill toggles that group between or and and. The interior wraps (pills
    /// and connectors as whole items) when the group outgrows the band.
    private func fieldGroup(_ group: ChipGroup) -> some View {
        FlowLayout(spacing: 4, fitsWidth: true) {
            Text(group.field + ":")
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .padding(.vertical, 3)   // match the pills' height so rows align
            ForEach(Array(group.chips.enumerated()), id: \.element.id) { index, chip in
                if index > 0 {
                    TextPillButton(title: state.groupOperator(for: group.field),
                                   tint: Theme.accent, filled: true) {
                        state.toggleGroupOperator(for: group.field)
                    }
                    .help("Click to switch between OR and AND")
                }
                chipView(chip, showField: false)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius).fill(Color.secondary.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius).stroke(.quaternary))
    }

    private func chipView(_ chip: SearchChip, showField: Bool) -> some View {
        SearchChipView(chip: chip, showField: showField,
                       armed: state.selectedSearchChip == chip.id,
                       toggle: { state.toggleSearchChip(chip) },
                       remove: { state.removeSearchChip(chip) })
    }
}

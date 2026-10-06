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
    /// Per-view collapse (JSON array of hidden view ids — see
    /// SearchStripVisibility). Read/written only through that helper.
    @AppStorage(SearchStripVisibility.storageKey) private var hiddenViewsRaw = ""

    var body: some View {
        if collapsed {
            collapsedBand
        } else {
            expandedBand
        }
    }

    /// The query always applies (a Nest IS its query) — collapse is purely
    /// visual, so the collapsed band still names the condition count: the
    /// one-glance "this view is a query" signal, and the click target to
    /// unroll it again.
    private var collapsedBand: some View {
        // Trailing-aligned so the toggle lives in the SAME corner as the
        // expanded band's chevron — collapse/expand never makes the control
        // jump across the window.
        HStack {
            Spacer()
            TextPillButton(title: "\(state.searchChips.count) condition\(state.searchChips.count == 1 ? "" : "s") ▸",
                           tint: .secondary) { toggleCollapsed() }
                .help("Show this view's filter conditions")
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
    }

    private var expandedBand: some View {
        // Multi-chip field groups are full-width rows (the bordered box runs
        // side to side); loose chips — single-chip fields + excludes — share
        // one wrapping flow row. The collapse chevron rides the band's corner
        // as an overlay, so it never costs the layout a row of its own.
        VStack(alignment: .leading, spacing: 6) {
            ForEach(multiChipGroups, id: \.field) { group in
                fieldGroup(group)
            }
            if !looseChips.isEmpty {
                // fitsWidth: wider-than-the-window content wraps instead of clipping.
                FlowLayout(spacing: 6, fitsWidth: true) {
                    ForEach(looseChips) { chip in
                        chipView(chip, showField: true)
                    }
                }
            }
            // Melt-to-raw lives in the search bar's {} button (mode toggle).
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 12).padding(.trailing, 30)   // corner room for the chevron
        .padding(.vertical, 6)
        .overlay(alignment: .topTrailing) {
            collapseButton.padding(.trailing, 8).padding(.top, 4)
        }
    }

    // MARK: - Collapse (per-view, remembered)

    private var collapsed: Bool {
        SearchStripVisibility.isHidden(in: hiddenViewsRaw, view: state.sidebarSelection?.rawString)
    }

    private func toggleCollapsed() {
        hiddenViewsRaw = SearchStripVisibility.toggling(hiddenViewsRaw,
                                                        view: state.sidebarSelection?.rawString)
    }

    /// Quiet corner control (top-trailing overlay) — small on purpose: it
    /// must not read as another chip.
    private var collapseButton: some View {
        HoverIconButton(size: CGSize(width: 18, height: 18),
                        action: { toggleCollapsed() }) {
            Image(systemName: "chevron.up")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .help("Hide this view's filter conditions")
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

    /// Groups that render as bordered full-width boxes (2+ chips on a field).
    private var multiChipGroups: [ChipGroup] {
        includeGroups.filter { $0.chips.count > 1 }
    }

    /// Everything that renders as a standalone pill in the shared flow row:
    /// single-chip fields first (mirroring the group order), then excludes.
    private var looseChips: [SearchChip] {
        includeGroups.filter { $0.chips.count == 1 }.map { $0.chips[0] } + excludes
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
        .frame(maxWidth: .infinity, alignment: .leading)   // the box runs side to side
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

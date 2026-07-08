import SwiftUI

/// The empty state for a search that matched nothing: alongside the bare
/// "no results", it counts what each active chip is COSTING — "remove
/// `from:acme` and you'd have 132 matches" — and offers the drops as one-click
/// pills, best rescue first. Counts run against the live index (same
/// `notmuch count` the dropdown rows use); a chip whose removal still yields
/// zero isn't offered.
struct ZeroResultsRescue: View {
    @EnvironmentObject var state: AppState

    private struct Rescue: Identifiable {
        let chip: SearchChip
        let count: Int
        var id: UUID { chip.id }
    }

    @State private var rescues: [Rescue] = []

    var body: some View {
        VStack(spacing: 18) {
            NestEmptyState(message: "No matching messages",
                           detail: "Nothing matches this search.")
            if !rescues.isEmpty {
                VStack(spacing: 8) {
                    Text("Try removing a filter")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    ForEach(rescues) { rescue in
                        TextPillButton(title: "✕ \(rescue.chip.queryToken)   →   \(rescue.count.formatted()) matches",
                                       tint: Theme.accent) {
                            state.removeSearchChip(rescue.chip)
                        }
                    }
                }
            }
        }
        // Recompute when the chips / text / scope change; the key cancels a
        // stale pass. Small debounce — the user may be mid-edit.
        .task(id: rescueKey) {
            rescues = []
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            var found: [Rescue] = []
            for chip in state.searchChips.prefix(8) {
                guard !Task.isCancelled else { return }
                if let n = await state.count(dropping: chip), n > 0 {
                    found.append(Rescue(chip: chip, count: n))
                }
            }
            guard !Task.isCancelled else { return }
            rescues = Array(found.sorted { $0.count > $1.count }.prefix(3))
        }
    }

    private var rescueKey: String {
        state.searchChips.map(\.id.uuidString).joined(separator: "|")
            + "#" + state.debouncedSearchText + "#" + state.effectiveQuery.string
    }
}

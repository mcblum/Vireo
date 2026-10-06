import SwiftUI

/// Shown when the current mailbox has no messages to display (#29 — moved verbatim from
/// `MessageListView.emptyState`). The most important case is a fresh account mid-initial-sync
/// — explain it rather than render a blank pane the user can't make sense of. Mounted only
/// while the list is empty; it observes `SyncEngine` itself (the column shell no longer
/// does), and takes the search chips / quick filters it names as values from the shell.
struct ThreadListEmptyState: View {
    @EnvironmentObject var syncEngine: SyncEngine
    let scope: Scope

    /// What the empty state names, from AppState via the column shell.
    struct Scope: Equatable {
        var hasSearchChips: Bool
        var listFilters: Set<ListFilter>
    }
    /// The one-click out of the quick filters (`state.listFilters = []`).
    let clearFilters: () -> Void

    var body: some View {
        if syncEngine.status == .syncing, syncEngine.lastSyncDate == nil {
            // Claim "initial sync" ONLY before a sync has completed this launch.
            // This used to show for ANY empty view during ANY background sync —
            // an empty Spam folder read as the app eternally re-syncing.
            ContentUnavailableView {
                VStack(spacing: 14) {
                    // The brand bird, looping — a first sync can run for minutes, so
                    // give the wait some life instead of a static symbol.
                    VireoBirdMark(color: Theme.accent)
                        .frame(width: 104, height: 92)
                    Text("Performing initial sync")
                }
            } description: {
                SyncingEmptyDescription()
            }
        } else if scope.hasSearchChips {
            // A structured search that matched nothing — offer the chip drops
            // that would rescue it, with live counts (ZeroResultsRescue).
            ZeroResultsRescue()
        } else if !scope.listFilters.isEmpty {
            // The quick filters are sticky across views — switch to a view with
            // no unread and an unexplained empty pane reads as "didn't load".
            // Name the filter and offer the one-click out.
            VStack(spacing: 14) {
                NestEmptyState(message: "No matching messages",
                               detail: "Nothing in this view matches the \(filterNames) filter\(scope.listFilters.count > 1 ? "s" : "").")
                TextPillButton(title: "Clear Filters", tint: Theme.accent) {
                    clearFilters()
                }
            }
        } else {
            NestEmptyState(message: "No messages")
        }
    }

    /// "Unread + Flagged" — the active quick filters, for the empty-state text.
    private var filterNames: String {
        ListFilter.allCases.filter { scope.listFilters.contains($0) }
            .map(\.title).joined(separator: " + ")
    }
}

/// Placeholder rows while a folder/search query loads — interaction never
/// blocks (the sidebar/filters update instantly), only the results wait.
struct ThreadListSkeleton: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(0..<14, id: \.self) { _ in SkeletonRow() }
            }
            .padding(.horizontal, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// The "Downloading messages…" line under the initial-sync empty state — its own
/// view so per-message progress ticks re-render just this Text, not the list body.
private struct SyncingEmptyDescription: View {
    @EnvironmentObject var syncActivity: SyncActivity
    var body: some View {
        if let p = syncActivity.progress, p.total > 0 {
            Text("Downloading messages… \(p.done.formatted()) of \(p.total.formatted()). They'll appear here as they're indexed.")
        } else {
            Text("Downloading messages. They'll appear here as they're indexed.")
        }
    }
}

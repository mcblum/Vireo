import SwiftUI

// The message list's header controls (#29 — moved verbatim from `MessageListView`), each a
// struct taking exactly what it reads: the View chip gets the filters/sort as values, the
// sync button observes `SyncEngine` itself (the only header control that reads it), and
// compose holds the store only to call `newDraft()`. The column shell lays them out
// (`listBar` / `narrowToolbarRow`) and no longer observes `SyncEngine` at all.

/// Header controls share ONE height (`Theme.headerControlHeight`) — the
/// search field, the View chip, its ✕, sync and compose — in every layout.
enum ListHeaderMetrics {
    static let buttonSize = CGSize(width: Theme.headerControlHeight,
                                   height: Theme.headerControlHeight)
}

/// The ONE labeled control for everything secondary about the list:
/// quick filters and sort order, in a `MenuPanel` popover whose active
/// rows wear the list's own selection bar (no checkmarks; 2026-10-02).
/// Sync lives on the sync button beside it and ⇧⌘N. While a filter is on
/// the chip goes accent and names it ("Unread · Flagged") and a clear ✕
/// sits beside it — one click back to everything (`ListViewMenuSummary`).
/// Behaviour is untouched: the toggles write the same `state.listFilters`
/// the pills did (Unread/Flagged/Attachments narrow the QUERY via
/// `QueryBuilder.listFilterTerms`; Multiple-message threads stays
/// client-side), the sort is the same client-side `sortNewestFirst`.
struct ListViewMenuChip: View {
    let filters: Set<ListFilter>
    let newestFirst: Bool
    /// Narrow single-row header only — in two-row mode the chip
    /// sits in the roomy titlebar strip and keeps its words.
    let compactTitle: Bool
    /// For the panel (it observes the store itself) and the ✕ — not observed here.
    let state: AppState

    var body: some View {
        let active = ListViewMenuSummary.isActive(filters: filters)
        HStack(spacing: 4) {
            MenuChip(title: ListViewMenuSummary.title(filters: filters, newestFirst: newestFirst),
                     compactTitle: compactTitle
                        ? ListViewMenuSummary.compactTitle(filters: filters) : nil,
                     systemImage: "line.3.horizontal.decrease",
                     active: active,
                     height: Theme.headerControlHeight,
                     help: ListViewMenuSummary.help(filters: filters, newestFirst: newestFirst),
                     accessibilityID: "list.viewMenu") {
                ListViewPanelView(state: state)
            }
            if active {
                HoverIconButton(size: CGSize(width: Theme.headerControlHeight, height: Theme.headerControlHeight),
                                action: { state.listFilters = [] }) {
                    Image(systemName: "xmark").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                }
                .help("Clear filters — show everything")
                .accessibilityLabel("Clear filters")
                .accessibilityIdentifier("list.clearFilters")
            }
        }
    }
}

/// Sync back in reach (2026-10-02): a quiet icon button beside compose —
/// a spinner while syncing (disabled), `arrow.clockwise` otherwise.
/// File ▸ Sync Now (⇧⌘N) does the same thing (the View panel has no
/// sync row — this button already shows the spinner); the
/// footer (`SyncFooter`) keeps the progress and "Sync failed" + Retry.
struct ListSyncButton: View {
    /// Passed in, not read from the environment: in narrow mode this button lives in a
    /// window-toolbar item, and toolbar-hosted content is the one place an
    /// `@EnvironmentObject` lookup isn't something to lean on.
    @ObservedObject var syncEngine: SyncEngine
    /// `refreshMail()` only — not observed.
    let state: AppState

    var body: some View {
        HoverIconButton(size: ListHeaderMetrics.buttonSize,
                        disabled: !SyncControlCopy.isEnabled(syncEngine.status),
                        action: { state.refreshMail() }) {
            if syncEngine.status == .syncing {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "arrow.clockwise")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .help(SyncControlCopy.buttonHelp(syncEngine.status))
        .accessibilityLabel(SyncControlCopy.menuTitle(syncEngine.status))
        .accessibilityIdentifier("list.sync")
    }
}

/// New Message (⌘N).
struct ListComposeButton: View {
    /// `newDraft()` only — not observed.
    let state: AppState

    var body: some View {
        HoverIconButton(size: ListHeaderMetrics.buttonSize, action: { state.newDraft() }) {
            Image(systemName: "square.and.pencil")
                .font(.body)
                .foregroundStyle(Theme.accent)
        }
        .help("New Message (⌘N)")
        .keyboardShortcut("n", modifiers: .command)
    }
}

/// Column header for the compact (bottom-layout) list: From | Subject | Date,
/// with the column drag handles mounted HERE once — the rows just mirror the
/// resolved widths, so a drag realigns the whole list.
struct ListCompactColumnHeader: View {
    @AppStorage(TextSize.storageKey) private var textSizeRaw = TextSize.standard.rawValue
    @AppStorage(CompactListColumns.senderKey) private var compactSenderStored = 0.0
    @AppStorage(CompactListColumns.dateKey) private var compactDateStored = 0.0

    var body: some View {
        let ts = TextSize.from(textSizeRaw)
        let senderW = CompactListColumns.sender(compactSenderStored, textSize: ts)
        let dateW = CompactListColumns.date(compactDateStored, textSize: ts)
        HStack(spacing: 6) {
            Text("From")
                .frame(width: senderW, alignment: .leading)
                .overlay(alignment: .trailing) {
                    PaneResizeHandle(.leadingWidth, value: senderWidthBinding,
                                     bounds: CompactListColumns.senderBounds)
                        .frame(width: 10)
                        .frame(maxHeight: .infinity)
                        .offset(x: 5)
                }
            Text("Subject")
            Spacer(minLength: 6)
            Text("Date")
                .frame(width: dateW, alignment: .trailing)
                .overlay(alignment: .leading) {
                    PaneResizeHandle(.width, value: dateWidthBinding,
                                     bounds: CompactListColumns.dateBounds)
                        .frame(width: 10)
                        .frame(maxHeight: .infinity)
                        .offset(x: -5)
                }
        }
        .font(Theme.listCaption(ts))
        .foregroundStyle(.secondary)
        // Match the row insets exactly (edge + unread-dot gutter) so the header
        // labels sit flush over their columns.
        .padding(.leading, Theme.listRowLeadingInset)
        .padding(.trailing, Theme.listRowTrailingInset)
        .frame(height: 20)
    }

    /// Handle bindings resolve the 0-sentinel to the live default, so a first
    /// drag anchors on the width that's actually on screen, and write back
    /// absolute widths.
    private var senderWidthBinding: Binding<Double> {
        Binding(get: { Double(CompactListColumns.sender(compactSenderStored,
                                                        textSize: TextSize.from(textSizeRaw))) },
                set: { compactSenderStored = $0 })
    }
    private var dateWidthBinding: Binding<Double> {
        Binding(get: { Double(CompactListColumns.date(compactDateStored,
                                                      textSize: TextSize.from(textSizeRaw))) },
                set: { compactDateStored = $0 })
    }
}

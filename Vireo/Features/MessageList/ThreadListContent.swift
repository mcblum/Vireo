import SwiftUI

/// The list column's body below the header (#29): skeleton while a query loads, the empty
/// state, or the table. Observes `ThreadListModel` ONLY — a list commit (rows, badges,
/// expansion, the loading flag) re-renders this and the table, never the column shell.
/// Everything else arrives as values from the shell, which observes AppState anyway: the L0
/// read/flag overlays, the row height, and the action set.
struct ThreadListContent: View {
    @ObservedObject var model: ThreadListModel
    /// Optimistically-read thread ids (AppState's L0 overlay) → dot cleared per-row.
    let read: Set<String>
    /// Optimistic flag overlay (message-id keyed) → star per-row before the tag write lands.
    let flags: [String: Bool]
    let rowHeight: CGFloat
    /// The chips / quick filters the empty state names.
    let emptyScope: ThreadListEmptyState.Scope
    let actions: ThreadListActions

    var body: some View {
        if model.isLoading {
            ThreadListSkeleton()
        } else if model.displayed.isEmpty {
            // Fill the column so an empty folder doesn't let the pane collapse
            // (the footer must stay pinned to the bottom).
            ThreadListEmptyState(scope: emptyScope, clearFilters: { [state = actions.state] in state.listFilters = [] })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ThreadListTable(model: model, read: read, flags: flags,
                            rowHeight: rowHeight, actions: actions)
        }
    }
}

/// Equal when the values it draws are unchanged. `model` and `actions` are left out on
/// purpose: the model is the shell's for its whole lifetime (observed here, so its own
/// publishes re-render this regardless), and `actions` is references (model, store,
/// `openWindow`) plus bindings into the shell's `@State` — all stable, so a skipped pass
/// keeps a valid copy. Without this, every AppState publish the shell sees (sidebar,
/// status, overlays elsewhere) re-ran the table host and `updateNSView` for nothing.
extension ThreadListContent: Equatable {
    nonisolated static func == (lhs: ThreadListContent, rhs: ThreadListContent) -> Bool {
        lhs.read == rhs.read && lhs.flags == rhs.flags && lhs.rowHeight == rhs.rowHeight
            && lhs.emptyScope == rhs.emptyScope
    }
}

/// The `ThreadTableView` host: the model's rows/badges/expansion plus the selection, which is
/// the table's own input (`SelectionModel` — the per-click store, observed HERE rather than by
/// the column shell, so a click re-renders the table host and nothing above it).
struct ThreadListTable: View {
    @ObservedObject var model: ThreadListModel
    @EnvironmentObject var selection: SelectionModel  // per-click churn — observed here, not via AppState
    let read: Set<String>
    let flags: [String: Bool]
    let rowHeight: CGFloat
    let actions: ThreadListActions

    var body: some View {
        // NSTableView-backed (ThreadTableView): reuses ~visible row views,
        // constant row height, native scroll — the full 56k mailbox is instant.
        ThreadTableView(
            threads: model.displayed,
            verdicts: model.verdicts,
            read: read,
            reminders: model.reminderIDs,
            flags: flags,
            pops: model.pops,
            foldersByThread: model.foldersByThread,
            version: model.listVersion,
            badgeVersion: model.badgeVersion,
            rowHeight: rowHeight,
            expanded: model.expanded,
            previews: model.previews,
            showAllThreads: model.showAllThreads,
            focusedID: selection.focusedMessageID,
            // Selecting a thread clears any single-message focus (back to the
            // conversation); sub-message taps set focus instead.
            selection: selectionBinding,
            scrollTargetID: model.scrollTarget,
            onToggleExpand: { model.toggleExpand($0) },
            onSelectChild: { top, id in actions.state.focusMessage(top: top, id: id) },
            onShowAll: { model.showAllThreads.insert($0) },
            onClearFocus: { if selection.focusedMessageID != nil { selection.focusedMessageID = nil } },
            menu: { AnyView(actions.contextMenu(for: $0)) },
            childMenu: { AnyView(actions.childContextMenu(for: $0)) },
            onMove: { model.moveSelection(by: $0) },
            onChar: { actions.handleTriageChar($0) },
            onDelete: { actions.deleteKeyPressed() },
            onSelectAll: { selection.selectedMessageIDs = Set(model.displayed.map(\.id)) },
            composeOpen: { actions.state.composeDraft != nil }
        )
    }

    private var selectionBinding: Binding<Set<String>> {
        Binding(
            get: { selection.selectedMessageIDs },
            set: { selection.selectedMessageIDs = $0; selection.focusedMessageID = nil }
        )
    }
}

/// Footer: sync status (left) + message count (right). Top stays reserved for newest mail.
/// Bottom bar — a child view (SyncFooter) on purpose: it's the only part of the list that
/// reads the high-frequency SyncActivity progress, so per-tick renders during a sync touch
/// just that small view, never the column. This wrapper reads the count/cap from the model.
struct ThreadListFooter: View {
    @ObservedObject var model: ThreadListModel

    var body: some View {
        SyncFooter(messageCount: model.messageCount, isCapped: model.isCapped,
                   isLoadingAll: model.loadAll && model.listIsCapped, loadAll: $model.loadAll)
    }
}

/// Bottom layout: the footer's inputs travel up `ListFooterPreference` and
/// RootView.stackedDetail hosts the same SyncFooter at the WINDOW bottom (below the reader).
/// Emitted from a background of the column so only this view re-renders per model publish.
struct ThreadListFooterPreferenceEmitter: View {
    @ObservedObject var model: ThreadListModel
    let compact: Bool

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .preference(key: ListFooterPreference.Key.self,
                        value: compact ? ListFooterPreference(
                            messageCount: model.messageCount, isCapped: model.isCapped,
                            isLoadingAll: model.loadAll && model.listIsCapped,
                            onLoadAll: { [model] in model.loadAll = true }) : nil)
    }
}

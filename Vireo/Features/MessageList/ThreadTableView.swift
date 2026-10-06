import SwiftUI
import AppKit

/// The selectable thread list, backed by AppKit's `NSTableView`. SwiftUI's `List`
/// can't disable its automatic diffing, and `LazyVStack` never frees off-screen rows
/// — both melt down at tens of thousands of rows. `NSTableView` reuses a tiny pool of
/// row views (only the ~visible rows ever exist), uses a constant row height (no
/// measurement), and scrolls natively, so the full 56k mailbox is instant. Row CONTENT
/// is still our SwiftUI `ThreadRow`, hosted in each reused cell, so the look is identical.
/// (See kean.blog/post/not-list — same diagnosis and fix.)
struct ThreadTableView: NSViewRepresentable {
    let threads: [ThreadSummary]
    let verdicts: [String: AssistantBadge]
    let read: Set<String>                  // optimistically-read thread ids → dot cleared per-row, no full reload
    let reminders: Set<String>             // topMessageIDs with a pending reminder → bell per-row (read-set pattern)
    let flags: [String: Bool]              // optimistic flag overlay (message-id keyed) → star per-row before the tag write lands
    let pops: PopLedger                    // flag/remind gesture pops — the row's icon consumes exactly once
    /// threadID → label leaf names (0.0.74). Resolved ONCE per reload by the
    /// list, not per row: the index is a dictionary lookup, but reading an
    /// ObservableObject inside every hosted cell would defeat the row's
    /// Equatable gate.
    let foldersByThread: [String: [String]]
    let version: Int                       // rebuild the flat model only when this changes
    let badgeVersion: Int                  // verdict badges changed → reload visible rows only, no rebuild
    let rowHeight: CGFloat
    let expanded: Set<String>
    let previews: [String: [ParsedMessage]]
    let showAllThreads: Set<String>        // threadIDs widened past the compact window
    let focusedID: String?
    @Binding var selection: Set<String>    // selected THREAD ids
    let scrollTargetID: String?
    let onToggleExpand: (ThreadSummary) -> Void
    let onSelectChild: (_ threadTop: String, _ messageID: String) -> Void
    let onShowAll: (_ threadID: String) -> Void   // "Show all N messages" row
    let onClearFocus: () -> Void           // clicking a thread row returns to its conversation
    let menu: (ThreadSummary) -> AnyView
    let childMenu: (ParsedMessage) -> AnyView   // expanded sub-row right-click (message-scoped)
    let onMove: (Int) -> Void              // j / k
    let onChar: (Character) -> Bool        // e/#/s/u/r/a/f/! → was it handled?
    let onDelete: () -> Void
    let onSelectAll: () -> Void
    let composeOpen: () -> Bool            // gate for the window-level key fallback

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = PMTableView()
        table.coord = context.coordinator
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        table.usesAutomaticRowHeights = false
        table.rowHeight = rowHeight
        context.coordinator.appliedRowHeight = rowHeight
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .regular
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        context.coordinator.table = table
        context.coordinator.rebuild()
        // Take key focus once so arrow keys work without a click first (but never on
        // later updates — that would steal focus from the search field).
        DispatchQueue.main.async { [weak table] in
            guard let table, table.window?.firstResponder is NSText == false else { return }
            table.window?.makeFirstResponder(table)
        }
        // Persist the column width as the user drags the divider (after initial layout
        // settles, so a transient launch width never clobbers the saved value).
        let coordinator = context.coordinator
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak scroll] in
            if let scroll { coordinator.observeColumnWidth(scroll) }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        // Row height only changes when the summaries toggle flips — reload all rows then.
        // Compare against our OWN last-applied value (not `t.rowHeight`, whose getter can
        // drift), so this can't fire a scroll-resetting reloadData on every click.
        if let t = c.table, c.appliedRowHeight != rowHeight {
            c.appliedRowHeight = rowHeight
            t.rowHeight = rowHeight
            t.reloadData()
        }
        // Adopt the new optimistic-read set, noting which rows' dot flipped so we can reload
        // just those. (A full rebuild below already renders the adopted set.)
        let flippedRead = c.read == read ? [] : c.read.symmetricDifference(read)
        c.read = read
        // Same single-row treatment for reminder bells (set/cancelled → one row).
        let flippedReminders = c.reminders == reminders ? [] : c.reminders.symmetricDifference(reminders)
        c.reminders = reminders
        // Optimistic flag stars: overlay is message-id keyed; map flips to the
        // thread rows whose star they drive. A tag write stuck behind heavy
        // background churn (the v4 re-screen's 50s queue, field find
        // 2026-08-04) no longer delays the star the user just clicked.
        var flippedFlagThreads: Set<String> = []
        if c.flags != flags {
            let changed = Set(c.flags.keys).symmetricDifference(flags.keys)
                .union(flags.keys.filter { c.flags[$0] != flags[$0] })
            flippedFlagThreads = Set(threads.filter { changed.contains($0.topMessageID) }.map(\.id))
            c.flags = flags
        }
        let badgeChanged = c.badgeVersion != badgeVersion
        c.badgeVersion = badgeVersion
        // Sub-message focus: the focused child row draws its own accent fill, but
        // a focus change hits none of the other reload triggers — re-render the
        // rows whose focus flipped or the selection highlight never shows.
        let focusFlipped: Set<String> = c.focusedID == focusedID
            ? [] : Set([c.focusedID, focusedID].compactMap { $0 })
        c.focusedID = focusedID
        let oldVerdicts = c.verdicts, oldLabels = c.labels
        c.verdicts = verdicts
        c.labels = foldersByThread
        // Rebuild on data/expansion changes AND when an expanded thread's previews finish
        // loading (async) — otherwise the just-expanded children never appear until some
        // later change forces a rebuild (the "click the caret 3 times" bug). Spliced, not
        // reloaded (#18): only the rows that came, went or changed are touched.
        var reconfiguredAll = false
        var fresh = IndexSet()   // rows the rebuild already rendered from the new inputs
        if c.version != version || c.expanded != expanded || c.previews != previews
            || c.showAllThreads != showAllThreads {
            let carets = c.expanded.symmetricDifference(expanded)   // parent rows whose caret flipped
            c.version = version
            c.expanded = expanded
            c.previews = previews
            c.showAllThreads = showAllThreads
            let update = c.rebuild(caretFlips: carets)
            reconfiguredAll = update.isFull   // a full pass renders every overlay below
            fresh = update.changed.union(update.inserted)
        }
        if !reconfiguredAll {
            var rows = c.rows(forThreadIDs: flippedRead)              // opened-message dot → one row
                .union(c.rows(forMessageIDs: focusFlipped))           // child focus highlight on/off
                .union(c.rows(forThreadIDs: flippedReminders))        // bell appeared/disappeared
                .union(c.rows(forThreadIDs: flippedFlagThreads))      // star appeared/disappeared (optimistic)
            if badgeChanged || oldLabels != foldersByThread {         // verdicts landed / label pills moved
                rows.formUnion(c.onScreenRows { $0.overlay(verdicts: oldVerdicts, labels: oldLabels)
                    != $0.overlay(verdicts: verdicts, labels: foldersByThread) })
            }
            c.reload(rows.subtracting(fresh))
        }
        c.applySelection(selection)
        // Two selection levels (ListSelectionLevel): a focus change moves the
        // "active" row between a parent and its child without touching the
        // table selection — re-decorate the visible row views.
        if !focusFlipped.isEmpty { c.refreshSelectionDecorations() }
        if let target = scrollTargetID {
            if target != c.lastScrollTarget { c.lastScrollTarget = target; c.scrollTo(id: target) }
        } else {
            c.lastScrollTarget = nil   // cleared → a later set to the same id scrolls again
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: ThreadTableView
        weak var table: NSTableView?
        private(set) var model = ThreadListRows()   // the flat row model + id index (#18)
        var items: [ThreadRowItem] { model.items }
        var verdicts: [String: AssistantBadge] = [:]   // last-applied — a change reloads only the rows it moved
        var labels: [String: [String]] = [:]           // last-applied label pills, same
        var version = Int.min
        var badgeVersion = Int.min          // verdict badges; a bump reloads the on-screen rows whose badge moved
        var focusedID: String?              // last-applied sub-message focus (flips reload its rows)
        var expanded: Set<String> = []
        var previews: [String: [ParsedMessage]] = [:]
        var showAllThreads: Set<String> = []
        var read: Set<String> = []          // optimistic-read overlay; flips reload single rows
        var reminders: Set<String> = []     // pending-reminder overlay; flips reload single rows
        var flags: [String: Bool] = [:]     // optimistic flag overlay; flips reload single rows
        var appliedRowHeight: CGFloat = -1  // last rowHeight we applied (compare vs this, NOT the
                                            // NSTableView getter, which can drift and re-fire reloadData every click)
        var lastScrollTarget: String?
        private var applyingSelection = false
        // True between a user's click/arrow changing the table selection and the deferred
        // write of that selection into `parent.selection`. While set, `applySelection`
        // must NOT push the (now-stale) `parent.selection` back onto the table — otherwise
        // a concurrent `updateNSView` (a sync tick, an assistant verdict) reverts the click
        // before the deferred write lands. THIS was "clicking the second message doesn't select it".
        private var pendingUserSelection = false
        private var widthObserver: NSObjectProtocol?
        private weak var contentPane: NSView?

        init(_ parent: ThreadTableView) { self.parent = parent }
        deinit { if let widthObserver { NotificationCenter.default.removeObserver(widthObserver) } }

        /// Watch the enclosing split-view column and persist its width as the user drags,
        /// so it survives relaunch (SwiftUI keeps re-applying the column's `ideal`, so we
        /// feed that `ideal` from this saved value — see VireoApp `pmContentColWidth`).
        func observeColumnWidth(_ scroll: NSView) {
            guard widthObserver == nil else { return }
            var node: NSView? = scroll
            while let cur = node {
                if let split = cur.superview as? NSSplitView {
                    contentPane = cur   // the column = the split's child our list lives in
                    widthObserver = NotificationCenter.default.addObserver(
                        forName: NSSplitView.didResizeSubviewsNotification, object: split, queue: .main
                    ) { [weak self] _ in self?.persistColumnWidth() }
                    return
                }
                node = cur.superview
            }
        }
        private func persistColumnWidth() {
            // Right layout only: in the bottom layout the list fills the detail
            // column, and the enclosing split this observer found is the
            // sidebar's — persisting THAT pane's width would pin the stored
            // list width at its 560 clamp for the next side-by-side session.
            guard ReadingPaneLayout.current == .right else { return }
            // Same gate as SplitColumnWidthPersister: the sidebar auto-collapse
            // animation hands the list transient widths that must not persist.
            guard !SplitWidthPersistenceGate.isSuppressed else { return }
            guard let w = contentPane?.frame.width, w > 100 else { return }
            // Clamp before persisting: during a transient layout overflow the pane can
            // briefly measure far wider than the column's real max, and saving THAT would
            // make the stored `ideal` exceed the window next launch (pushing the sidebar
            // off-canvas). Keep it within the column's [min, max] bounds.
            let clamped = min(max(Double(w), 240), 560)
            let prev = AppDefaults.store.double(forKey: "pmContentColWidth")
            if abs(prev - clamped) > 6 { AppDefaults.store.set(clamped, forKey: "pmContentColWidth") }
        }

        /// Re-derive the flat row model and apply it to the table (#18): spliced — row
        /// removes/inserts plus in-place reloads of the rows that changed — when the
        /// change is small, every on-screen cell reconfigured in place when it isn't.
        /// Never a `reloadData()` teardown of hosted cells (`ThreadTableUpdater`).
        @discardableResult
        func rebuild(caretFlips: Set<String> = []) -> ThreadRowUpdate {
            let t0 = Date()
            let next = ThreadListRows(threads: parent.threads, expanded: parent.expanded,
                                      previews: parent.previews, showingAll: parent.showAllThreads)
            let onScreen = table.flatMap { Range($0.rows(in: $0.visibleRect)) } ?? 0..<0
            var update = ThreadRowUpdate.update(from: model, to: next, visible: onScreen)
            for tid in caretFlips {
                if let r = next.row(ofThreadID: tid), !update.inserted.contains(r) { update.changed.insert(r) }
            }
            let oldCount = model.items.count
            model = next
            defer {   // latency triage: a slow rebuild is a main-thread stall
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                if ms > 50 { DebugLog.info("list: rebuild \(items.count) row(s) took \(ms)ms") }
            }
            if let reason = update.fullReason {
                DebugLog.log("list: FULL rebuild — \(reason), \(items.count) row(s)")
            } else if !update.isEmpty {
                DebugLog.log("list: spliced −\(update.removed.count) +\(update.inserted.count) ~\(update.changed.count)")
            }
            guard let table else { return update }
            let signpost = update.isFull ? Signposts.begin("list FULL rebuild") : Signposts.begin("list splice")
            applyingSelection = true   // row removes/inserts move the selection; the binding is the truth
            ThreadTableUpdater.apply(update, to: table, oldCount: oldCount)
            applyingSelection = false
            applySelection(parent.selection)
            refreshSelectionDecorations()
            Signposts.end(signpost)
            return update
        }

        func applySelection(_ ids: Set<String>) {
            // Don't fight an in-flight user selection (see pendingUserSelection): the table
            // already shows what the user picked; forcing the stale binding value back would
            // revert it.
            guard let table, !pendingUserSelection else { return }
            var rows = IndexSet()
            for id in ids { if let i = model.index["t:" + id] { rows.insert(i) } }
            guard rows != table.selectedRowIndexes else { return }
            applyingSelection = true
            table.selectRowIndexes(rows, byExtendingSelection: false)
            applyingSelection = false
            refreshSelectionDecorations()
        }

        // MARK: Selection levels (ListSelectionLevel)

        /// The level one row draws at, from the table's LIVE selection (not the
        /// deferred binding — a click must re-decorate before it commits).
        func selectionLevel(forRow row: Int) -> ListSelectionLevel {
            guard let table, items.indices.contains(row) else { return .none }
            func threadSelected(_ top: String) -> Bool {
                model.index["t:" + top].map(table.selectedRowIndexes.contains) ?? false
            }
            switch items[row] {
            case .thread(let t):
                return .threadRow(isSelected: table.selectedRowIndexes.contains(row),
                                  activeChildShown: activeChildShown(inThread: t.topMessageID))
            case .child(let m, let top, _):
                return .childRow(isFocused: m.id == parent.focusedID, threadSelected: threadSelected(top))
            case .showAll(_, let top, _):
                return .showAllRow(threadSelected: threadSelected(top))
            }
        }

        /// Whether the focused message is one of THIS thread's visible child rows.
        private func activeChildShown(inThread top: String) -> Bool {
            guard let fid = parent.focusedID, let i = model.index["c:" + fid],
                  case .child(_, let childTop, _) = items[i] else { return false }
            return childTop == top
        }

        /// Push the current level onto every on-screen row view (off-screen
        /// rows get theirs in `didAdd` as they scroll in). O(visible).
        func refreshSelectionDecorations() {
            guard let table else { return }
            let r = table.rows(in: table.visibleRect)
            guard r.length > 0 else { return }
            for row in r.location..<(r.location + r.length) {
                (table.rowView(atRow: row, makeIfNecessary: false) as? BrandSelectionRowView)?
                    .level = selectionLevel(forRow: row)
            }
        }

        func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
            (rowView as? BrandSelectionRowView)?.level = selectionLevel(forRow: row)
        }

        /// Rows for these thread ids (e.g. an optimistic-read dot flip on open) — O(changed)
        /// via the row index, so a flip reloads one row, not the whole table.
        func rows(forThreadIDs ids: Set<String>) -> IndexSet {
            IndexSet(ids.compactMap { model.index["t:" + $0] })
        }

        /// The row(s) showing these MESSAGE ids — child rows and, when the id is a thread
        /// top, the parent row too (focus can sit on either).
        func rows(forMessageIDs ids: Set<String>) -> IndexSet {
            IndexSet(ids.flatMap { [model.index["c:" + $0], model.index["t:" + $0]].compactMap { $0 } })
        }

        /// On-screen (and prepared) rows matching `test` — O(visible), so the assistant
        /// classifying 87k threads re-renders only the rows whose badge actually moved.
        func onScreenRows(where test: (ThreadRowItem) -> Bool) -> IndexSet {
            guard let table else { return [] }
            return ThreadTableUpdater.rowsWithViews(table).filteredIndexSet { items.indices.contains($0) && test(items[$0]) }
        }

        func reload(_ rows: IndexSet) {
            guard let table else { return }
            ThreadTableUpdater.reload(rows, in: table)
        }

        func scrollTo(id: String) {
            guard let table, let i = model.index["t:" + id] ?? model.index["c:" + id] else { return }
            table.scrollRowToVisible(i)
        }

        func item(at row: Int) -> ThreadRowItem? { items.indices.contains(row) ? items[row] : nil }

        // MARK: NSTableViewDataSource / Delegate
        func numberOfRows(in tableView: NSTableView) -> Int { items.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("pmcell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? HostingCell) ?? HostingCell(id: id)
            cell.configure(item: items[row], coordinator: self)
            return cell
        }

        /// Custom row view so the native selection highlight is the brand accent, not the
        /// user's macOS system accent (NSTableView's `.regular` style paints with the
        /// system color otherwise — which read as a different pink than the sidebar).
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let id = NSUserInterfaceItemIdentifier("pmrow")
            if let v = tableView.makeView(withIdentifier: id, owner: self) as? BrandSelectionRowView { return v }
            let v = BrandSelectionRowView()
            v.identifier = id
            return v
        }

        // Children aren't "selected" — clicking one focuses the sub-message instead
        // (handled in PMTableView.mouseDown); arrow nav then skips them.
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            items[row].isThread
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applyingSelection, table != nil else { return }
            // Mark a user selection in flight so applySelection won't revert it from a
            // concurrent updateNSView before the deferred write below commits it.
            pendingUserSelection = true
            refreshSelectionDecorations()   // the conversation/active levels follow the click NOW
            // Defer the binding write OUT of this AppKit delegate callback. Writing
            // `parent.selection` mutates an @Published on AppState, and SwiftUI flushes
            // `updateNSView` SYNCHRONOUSLY in response — which calls reloadData/
            // selectRowIndexes, re-entering the table while we're still inside its own
            // selection delegate ("reentrant operation in its NSTableView delegate"
            // warning). That synchronous re-entry also re-fires the reader's
            // `.task(id:)` on every selection change — the reader-reload cycle behind
            // the "insane resources" report. Hopping to the next runloop tick lets this
            // callback return first; the row highlight is already drawn by AppKit, so
            // only the reader-pane load (already async) shifts by an imperceptible tick.
            // Re-read the live selection at flush time so rapid arrow-nav always lands
            // on the final row and stale indices (post-rebuild) are skipped.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingUserSelection = false   // always clear, even if we bail below
                guard let table = self.table, !self.applyingSelection else { return }
                let ids = table.selectedRowIndexes.compactMap { i -> String? in
                    guard self.items.indices.contains(i), case .thread(let t) = self.items[i] else { return nil }
                    return t.id
                }
                let newSelection = Set(ids)
                if self.parent.selection != newSelection { self.parent.selection = newSelection }
            }
        }

        /// The SwiftUI content for one row, told whether it's drawn over an emphasized
        /// (key) selection so it can flip to white text for contrast.
        @ViewBuilder func content(for item: ThreadRowItem, emphasis: RowEmphasis) -> some View {
            switch item {
            case .thread(let t):
                ThreadRow(thread: read.contains(t.id) ? t.markedRead() : t,   // optimistic-read overlay, per row
                          isExpanded: parent.expanded.contains(t.threadID),
                          badge: parent.verdicts[t.id],
                          hasReminder: reminders.contains(t.topMessageID),
                          flagOverride: flags[t.topMessageID],
                          pops: parent.pops,
                          labels: parent.foldersByThread[t.threadID] ?? [],
                          emphasis: emphasis,
                          onToggleExpand: { self.parent.onToggleExpand(t) })
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contextMenu { self.parent.menu(t) }
            case .child(let m, let top, let threadSubject):
                ThreadChildRow(message: m, focused: m.id == parent.focusedID,
                               showsSubject: ThreadSubject.differsMaterially(m.subject, from: threadSubject),
                               badge: parent.verdicts[m.id]) {
                    self.parent.onSelectChild(top, m.id)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                // Message-scoped menu (same as a conversation block) — rebuilt on
                // right-click like the thread rows (RowHostingView.onContextMenu).
                .contextMenu { self.parent.childMenu(m) }
            case .showAll(let threadID, _, let total):
                ThreadShowAllRow(total: total) { self.parent.onShowAll(threadID) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
    }
}

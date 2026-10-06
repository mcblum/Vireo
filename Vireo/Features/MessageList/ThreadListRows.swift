import AppKit

/// One row of the message list's flat model: a thread, one of an expanded
/// thread's child messages, or the compact window's "Show all N" row.
enum ThreadRowItem: Identifiable, Equatable {
    case thread(ThreadSummary)
    /// `threadSubject` — the parent row's subject, so the child can drop a
    /// subject that only restates it (ThreadSubject.differsMaterially).
    case child(ParsedMessage, parentTop: String, threadSubject: String)
    /// The compact window's closing "Show all N messages" row.
    case showAll(threadID: String, parentTop: String, total: Int)
    var id: String {
        switch self {
        case .thread(let t):            return "t:" + t.id
        case .child(let m, _, _):       return "c:" + m.id
        case .showAll(let tid, _, _):   return "s:" + tid
        }
    }
    var isThread: Bool { if case .thread = self { return true }; return false }

    /// What this row renders beyond its own data: its verdict badge and (thread
    /// rows) its label pills. A row whose overlay is unchanged needs no reload
    /// when a badge pass or a label refresh lands elsewhere in the list.
    struct Overlay: Equatable {
        var badge: AssistantBadge?
        var labels: [String]?
    }

    func overlay(verdicts: [String: AssistantBadge], labels: [String: [String]]) -> Overlay {
        switch self {
        case .thread(let t):      return Overlay(badge: verdicts[t.id], labels: labels[t.threadID])
        case .child(let m, _, _): return Overlay(badge: verdicts[m.id])
        case .showAll:            return Overlay()
        }
    }
}

/// The message list's flat row model plus its id → row index (#18 — the
/// reload model, extracted from `ThreadTableView.Coordinator`). A value: the
/// coordinator builds the next one, diffs it against the current one
/// (`update(from:to:)`), and swaps it in before the table applies the diff.
struct ThreadListRows {
    private(set) var items: [ThreadRowItem] = []
    /// `items.map(\.id)`, built once — the diff reads every id twice, and each
    /// `ThreadRowItem.id` read is a fresh string concatenation.
    private(set) var ids: [String] = []
    /// Row index by `ThreadRowItem.id` (`t:` / `c:` / `s:` prefixed).
    private(set) var index: [String: Int] = [:]

    init() {}

    /// Flatten threads (+ the compact window of each expanded thread's
    /// children). O(threads) — run only when the data or expansion changes,
    /// never on selection or scroll.
    init(threads: [ThreadSummary], expanded: Set<String>,
         previews: [String: [ParsedMessage]], showingAll: Set<String>) {
        var out: [ThreadRowItem] = []
        out.reserveCapacity(threads.count)
        for t in threads {
            out.append(.thread(t))
            guard expanded.contains(t.threadID) else { continue }
            // Compact window: newest few + "Show all N" (ExpandedThreadWindow).
            let window = ExpandedThreadWindow.window(previews[t.threadID] ?? [],
                                                     showingAll: showingAll.contains(t.threadID))
            for m in window.children {
                out.append(.child(m, parentTop: t.topMessageID, threadSubject: t.subject))
            }
            if let total = window.showAllTotal {
                out.append(.showAll(threadID: t.threadID, parentTop: t.topMessageID, total: total))
            }
        }
        self.init(items: out)
    }

    init(items: [ThreadRowItem]) {
        self.items = items
        ids = items.map(\.id)
        index.reserveCapacity(items.count)
        for (i, id) in ids.enumerated() { index[id] = i }
    }

    /// Ids are unique in every list notmuch hands us; if a row ever repeats,
    /// the index can't address it and the diff must not be trusted.
    var hasUniqueIDs: Bool { index.count == items.count }

    /// The row showing this thread (by `ThreadSummary.threadID`), if any.
    func row(ofThreadID threadID: String) -> Int? {
        items.firstIndex { if case .thread(let t) = $0 { return t.threadID == threadID }; return false }
    }
}

/// How the table gets from one row model to the next (#18).
///
/// A whole-table `reloadData()` tears down every visible row view and
/// re-hosts its SwiftUI cell — measured at 69–96 ms for 20 visible rows on
/// the perf tier, and the 300–850 ms `list: FULL rebuild` stalls in the
/// field. Nearly every list change is a few rows (a delete, an arrival, a
/// read flag), so the table applies the change as row removes/inserts plus
/// in-place reloads of the rows whose content changed (4–7 ms). Only a
/// change too big to splice is `isFull`, and even that reconfigures the
/// existing cells in place rather than re-hosting them.
struct ThreadRowUpdate: Equatable {
    /// Rows to remove, as indexes into the OLD model.
    var removed = IndexSet()
    /// Rows to insert, as indexes into the NEW model.
    var inserted = IndexSet()
    /// Rows kept in place whose content changed, as indexes into the NEW model.
    var changed = IndexSet()
    /// Why the change is applied whole (nil = spliced).
    var fullReason: String?

    var isFull: Bool { fullReason != nil }
    var isEmpty: Bool { !isFull && removed.isEmpty && inserted.isEmpty && changed.isEmpty }

    /// Above this many row removes + inserts, reconfiguring every on-screen
    /// cell in place is cheaper than splicing (and a re-sort or folder switch
    /// is not a splice anyway).
    static let maxSplicedRows = 200

    static func full(_ reason: String) -> ThreadRowUpdate { ThreadRowUpdate(fullReason: reason) }

    /// The diff from `old` to `new`, keyed by row id. Rows present in both
    /// stay put unless their relative order changed: the longest run of rows
    /// that kept their order stays, everything else is a remove + insert (a
    /// reply-bumped thread moving to the top is one of each, not a full
    /// reload). Pure; O(n log n).
    /// `visible` (the rows on screen now) catches the one case where a splice
    /// costs more than it saves: most of the screen showing rows that aren't on
    /// it now (a big shift, a folder switch sharing rows below the fold).
    static func update(from old: ThreadListRows, to new: ThreadListRows,
                       visible: Range<Int> = 0..<0,
                       maxSplicedRows: Int = maxSplicedRows) -> ThreadRowUpdate {
        if old.items.isEmpty { return new.items.isEmpty ? ThreadRowUpdate() : .full("initial load") }
        if old.items == new.items { return ThreadRowUpdate() }   // the common re-commit: nothing moved
        guard old.hasUniqueIDs, new.hasUniqueIDs else { return .full("duplicate row ids") }
        // Kept rows in OLD order, with their NEW positions.
        var keptOld: [Int] = []
        var keptNew: [Int] = []
        var removed = IndexSet()
        keptOld.reserveCapacity(old.ids.count)
        keptNew.reserveCapacity(old.ids.count)
        for (i, id) in old.ids.enumerated() {
            if let j = new.index[id] { keptOld.append(i); keptNew.append(j) } else { removed.insert(i) }
        }
        var inserted = IndexSet()
        for (j, id) in new.ids.enumerated() where old.index[id] == nil { inserted.insert(j) }
        let stable = longestIncreasingRun(keptNew)
        var changed = IndexSet()
        for (k, (i, j)) in zip(keptOld, keptNew).enumerated() {
            if stable.contains(k) {
                if old.items[i] != new.items[j] { changed.insert(j) }
            } else {
                removed.insert(i); inserted.insert(j)   // moved
            }
        }
        if removed.count + inserted.count > maxSplicedRows {
            return .full("\(removed.count + inserted.count) rows moved")
        }
        // Rows that will be on screen but aren't now each need a cell either way;
        // when they are most of the screen, reconfiguring in place beats splicing.
        let entering = visible.clamped(to: new.items.indices).filter { j in
            guard let i = old.index[new.ids[j]] else { return true }
            return !visible.contains(i)
        }.count
        if visible.count > 1, entering * 2 > visible.count {
            return .full("\(entering) of \(visible.count) visible rows new")
        }
        return ThreadRowUpdate(removed: removed, inserted: inserted, changed: changed)
    }

    /// Indexes (into `values`) of one longest strictly increasing subsequence —
    /// patience sorting, O(n log n).
    static func longestIncreasingRun(_ values: [Int]) -> Set<Int> {
        var tails: [Int] = []                       // index into values of each pile's top
        var previous = [Int](repeating: -1, count: values.count)
        for (k, v) in values.enumerated() {
            var lo = 0, hi = tails.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if values[tails[mid]] < v { lo = mid + 1 } else { hi = mid }
            }
            if lo > 0 { previous[k] = tails[lo - 1] }
            if lo == tails.count { tails.append(k) } else { tails[lo] = k }
        }
        var out = Set<Int>()
        var k = tails.last ?? -1
        while k >= 0 { out.insert(k); k = previous[k] }
        return out
    }
}

/// Applies a `ThreadRowUpdate` to the list's `NSTableView`, whose data source
/// already serves the NEW rows (#18). Main thread only, like the table
/// itself (not annotated: the table's coordinator isn't either).
enum ThreadTableUpdater {

    /// Splice, or reconfigure in place when `update.isFull`. `reloadData()`
    /// is used only when nothing is on screen yet, so a hosted cell is never
    /// torn down and re-hosted just because its row's data moved. The scroll
    /// position is pinned across the change, clamped if the content shrank.
    static func apply(_ update: ThreadRowUpdate, to table: NSTableView, oldCount: Int) {
        guard !update.isEmpty else { return }
        let scroll = table.enclosingScrollView
        let saved = scroll?.documentVisibleRect.origin
        if update.isFull {
            reloadInPlace(table, oldCount: oldCount)
        } else {
            if !update.removed.isEmpty || !update.inserted.isEmpty {
                table.beginUpdates()
                if !update.removed.isEmpty { table.removeRows(at: update.removed, withAnimation: []) }
                if !update.inserted.isEmpty { table.insertRows(at: update.inserted, withAnimation: []) }
                table.endUpdates()
            }
            reload(update.changed.intersection(rowsWithViews(table)), in: table)
        }
        if let scroll, let saved, saved.y > 0, let doc = scroll.documentView {
            let maxY = max(0, doc.frame.height - scroll.contentView.bounds.height)
            scroll.contentView.scroll(to: NSPoint(x: saved.x, y: min(saved.y, maxY)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    /// Match the row count, then reconfigure every row that has a view —
    /// `reloadData()`'s result without its teardown of the visible cells.
    private static func reloadInPlace(_ table: NSTableView, oldCount: Int) {
        let newCount = table.dataSource?.numberOfRows?(in: table) ?? 0
        guard oldCount > 0, table.numberOfRows == oldCount else { table.reloadData(); return }
        if newCount != oldCount {
            table.beginUpdates()
            if newCount < oldCount {
                table.removeRows(at: IndexSet(integersIn: newCount..<oldCount), withAnimation: [])
            } else {
                table.insertRows(at: IndexSet(integersIn: oldCount..<newCount), withAnimation: [])
            }
            table.endUpdates()
        }
        reload(rowsWithViews(table), in: table)
    }

    /// Rows the table currently holds views for — on screen plus any it has
    /// prepared just outside the visible rect. Rows without a view are built
    /// from the data source when they scroll in, so they never need a reload.
    static func rowsWithViews(_ table: NSTableView) -> IndexSet {
        var rows = IndexSet()
        table.enumerateAvailableRowViews { _, row in if row >= 0 { rows.insert(row) } }
        return rows
    }

    static func reload(_ rows: IndexSet, in table: NSTableView) {
        guard !rows.isEmpty else { return }
        table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: 0))
    }
}

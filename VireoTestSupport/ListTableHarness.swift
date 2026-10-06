import AppKit
import SwiftUI
@testable import Vireo

/// A real `ThreadTableView` in an offscreen `NSWindow` (#18). Shared by the
/// perf tier (main-thread budgets) and the unit suite (splice behaviour: cells
/// kept, selection and scroll held). Covers what `PerfListReloadTests`' table-less coordinator cannot: the
/// SwiftUI → `updateNSView` hop, `NSTableView` reloads, hosted-cell
/// configuration and the layout pass that builds the visible rows.
///
/// The window is never ordered front (no focus theft, nothing on screen);
/// `settle()` forces the layout + display the run loop would otherwise do on
/// the next frame, so a measurement includes the cells a real frame builds.
@MainActor
final class ListTableHarness {
    let window: NSWindow
    let host: NSHostingView<ThreadTableView>
    private(set) var version = 1
    private(set) var rows: [ThreadSummary]
    private(set) var verdicts: [String: AssistantBadge]
    private var labels: [String: [String]]
    var selection: Set<String>
    private var expanded: Set<String> = []
    private var previews: [String: [ParsedMessage]] = [:]

    /// Width × height of the list column — a tall window, so a realistic
    /// ~20 visible 80 pt card rows get hosted.
    static let size = NSSize(width: 520, height: 1_600)
    static let rowHeight: CGFloat = 80

    init(rows: [ThreadSummary], selected: String?) {
        self.rows = rows
        self.selection = selected.map { [$0] } ?? []
        // Every row carries a preview line, a third a verdict pill, one in
        // twelve a label pill: the shapes a real inbox renders.
        var v: [String: AssistantBadge] = [:]
        var l: [String: [String]] = [:]
        for (i, row) in rows.enumerated() {
            v[row.id] = AssistantBadge(snippet: "Preview text for row \(i), the opening line of the newest message in the thread.")
            if i % 12 == 0 { l[row.threadID] = ["Receipts"] }
        }
        verdicts = v
        labels = l
        window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host = NSHostingView(rootView: ThreadTableView.perfStub(rows: rows))
        host.rootView = makeTable()
        window.contentView = host
        settle()
    }

    var table: NSTableView { Self.find(NSTableView.self, in: host)! }
    var scrollView: NSScrollView { Self.find(NSScrollView.self, in: host)! }
    var coordinator: ThreadTableView.Coordinator { table.delegate as! ThreadTableView.Coordinator }

    /// Push new list data through SwiftUI exactly as `ThreadListTable` does
    /// (a new `ThreadTableView` value with a bumped `version`), then settle.
    func commit(rows newRows: [ThreadSummary], expanded: Set<String>? = nil,
                previews: [String: [ParsedMessage]]? = nil, bumpVersion: Bool = true) {
        rows = newRows
        if let expanded { self.expanded = expanded }
        if let previews { self.previews = previews }
        if bumpVersion { version += 1 }
        host.rootView = makeTable()
        settle()
    }

    func scroll(toRow row: Int) {
        table.scrollRowToVisible(row)
        settle()
    }

    /// The frame the run loop would draw next: layout (tiles + hosts the
    /// visible cells) and display.
    func settle() {
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func close() { window.close() }

    private func makeTable() -> ThreadTableView {
        ThreadTableView(
            threads: rows, verdicts: verdicts, read: [], reminders: [], flags: [:], pops: PopLedger(),
            foldersByThread: labels, version: version, badgeVersion: 0, rowHeight: Self.rowHeight,
            expanded: expanded, previews: previews, showAllThreads: [], focusedID: nil,
            selection: Binding(get: { self.selection }, set: { self.selection = $0 }),
            scrollTargetID: nil,
            onToggleExpand: { _ in }, onSelectChild: { _, _ in }, onShowAll: { _ in }, onClearFocus: {},
            menu: { ListTableHarness.menu(for: $0) }, childMenu: { _ in AnyView(EmptyView()) },
            onMove: { _ in }, onChar: { _ in false }, onDelete: {}, onSelectAll: {}, composeOpen: { false })
    }

    /// A context menu of the real one's shape — a dozen verbs plus Move and
    /// Label submenus over 17 folders — built per configured row, as the real
    /// (eager) `.contextMenu` is.
    static func menu(for thread: ThreadSummary) -> AnyView {
        AnyView(Group {
            ForEach(["Reply", "Reply All", "Forward", "Archive", "Trash", "Mark as Read", "Flag",
                     "Snooze", "Remind Me", "Mark as Spam", "Mute", "View Raw Source"], id: \.self) { verb in
                Button(verb) {}
            }
            Divider()
            Menu("Move to") {
                ForEach(folders, id: \.self) { Button($0) {} }
            }
            Menu("Label") {
                ForEach(folders, id: \.self) { Button($0) {} }
            }
        })
    }

    private static let folders = (0..<17).map { "Folder \($0)" }

    /// The hosted cell view currently showing `row`, if the table built one.
    func cellView(atRow row: Int) -> NSView? { table.view(atColumn: 0, row: row, makeIfNecessary: false) }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let v = view as? T { return v }
        for sub in view.subviews { if let hit = find(type, in: sub) { return hit } }
        return nil
    }
}

extension ThreadTableView {
    /// A placeholder value to construct the hosting view with before the
    /// harness (and its bindings) exist.
    @MainActor static func perfStub(rows: [ThreadSummary]) -> ThreadTableView {
        ThreadTableView(
            threads: [], verdicts: [:], read: [], reminders: [], flags: [:], pops: PopLedger(),
            foldersByThread: [:], version: 0, badgeVersion: 0, rowHeight: ListTableHarness.rowHeight,
            expanded: [], previews: [:], showAllThreads: [], focusedID: nil,
            selection: .constant([]), scrollTargetID: nil,
            onToggleExpand: { _ in }, onSelectChild: { _, _ in }, onShowAll: { _ in }, onClearFocus: {},
            menu: { _ in AnyView(EmptyView()) }, childMenu: { _ in AnyView(EmptyView()) },
            onMove: { _ in }, onChar: { _ in false }, onDelete: {}, onSelectAll: {}, composeOpen: { false })
    }
}

import SwiftUI
import AppKit

/// Generic `NSTableView`-backed list — the shared component for the app's smaller
/// scrollable lists (the assistant activity log, subscriptions). Same engine as the
/// message list's `ThreadTableView`: reused row views, native scroll, rows rendered
/// FULL-WIDTH (edge-to-edge). Rows self-size to their hosted SwiftUI content (these
/// lists are small and variable-height), and rows aren't table-selectable — each row
/// owns its own clicks/hover, so buttons inside it work and the highlight is whatever
/// the SwiftUI row draws (full width, since the cell spans the column). Bump `version`
/// whenever the items' data changes so the table reloads. See DESIGN.md `## Tables`.
struct NativeList<Item: Identifiable, RowContent: View>: NSViewRepresentable {
    let items: [Item]
    let version: Int                       // bump when item data changes → reload
    var topToken: Int = 0                  // bump to scroll back to the top (newest)
    /// FIXED row height per list (the caller sets it — taller for activity, shorter for
    /// subscriptions), exactly like the message list's ThreadTableView. Fixed heights mean the
    /// table never measures or re-measures a row, so rows can't reflow/animate into place. Row
    /// content taller than this clips; shorter content top-aligns.
    let rowHeight: CGFloat
    let content: (Item) -> RowContent

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .plain
        // FIXED row height (like the message list's ThreadTableView): the table never measures
        // a row, so nothing can re-measure/reflow/animate on layout or resize.
        table.usesAutomaticRowHeights = false
        table.rowHeight = rowHeight
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none    // rows draw their own hover; no native selection
        table.allowsEmptySelection = true
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("main"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay          // float the scrollbar; never steal layout width
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        context.coordinator.table = table
        context.coordinator.appliedRowHeight = rowHeight
        table.reloadData()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        if let t = c.table, c.appliedRowHeight != rowHeight {   // a differently-sized caller reused the view
            c.appliedRowHeight = rowHeight; t.rowHeight = rowHeight
        }
        if c.version != version { c.version = version; c.table?.reloadData() }
        if c.topToken != topToken {
            c.topToken = topToken
            if !items.isEmpty { c.table?.scrollRowToVisible(0) }
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: NativeList
        weak var table: NSTableView?
        var version = Int.min
        var topToken = 0
        var appliedRowHeight: CGFloat = -1
        init(_ parent: NativeList) { self.parent = parent }
        func numberOfRows(in tableView: NSTableView) -> Int { parent.items.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("nlcell")
            let cell = (tableView.makeView(withIdentifier: id, owner: self) as? GenericHostingCell) ?? GenericHostingCell(id: id)
            // Top-align the row content in the fixed-height cell so shorter rows sit at the top
            // (not vertically centered) — reads like a normal list; taller content clips.
            cell.host.rootView = AnyView(parent.content(parent.items[row]).frame(maxHeight: .infinity, alignment: .top))
            return cell
        }
        // Not table-selectable — rows handle their own clicks so inner buttons work.
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    }
}

/// A reusable self-sizing cell that hosts arbitrary SwiftUI content for `NativeList`.
final class GenericHostingCell: NSTableCellView {
    let host = NSHostingView(rootView: AnyView(EmptyView()))
    init(id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

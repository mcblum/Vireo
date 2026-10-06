import SwiftUI

/// Deliberate small-display floors for the main window. The columns get hard
/// minimum thicknesses (below the sidebar/list floors the header UIs clip even
/// in their compact layouts — see `ListColumnLayout`), and the window's minimum
/// reserves those two floors plus breathing room for the reader, which keeps
/// contracting FIRST per the holding priorities below. Kept coherent by
/// `WindowFloorsTests`.
enum WindowFloors {
    static let sidebar: CGFloat = 180
    static let list: CGFloat = 320
    /// The window-min reservation for a usable reader (not a split-item minimum).
    static let readerRoom: CGFloat = 380
    static let windowMinHeight: CGFloat = 560

    /// The reader's squeeze floor. The assistant panel lives INSIDE the detail column
    /// as the reader's sibling (an HStack, not SwiftUI's `.inspector`, which grows the
    /// window), so opening/widening it compresses the reader down to this width —
    /// internal WKWebView reflow/scroll below it is fine — and no further. It never
    /// touches the sidebar, the list, or the window width.
    static let readerFloor: CGFloat = 120
    /// The assistant panel's minimum width.
    static let inspectorMin: CGFloat = 300

    /// Two 1pt NSSplitView dividers ride between the columns.
    static let splitDividers: CGFloat = 2

    /// Bottom reading-pane layout (the list stacked over the reader). The list
    /// row's minimum height: search bar (toolbarHeight) + filter bar + footer
    /// + at least one summary-height row.
    static let listPaneMin: CGFloat = 180
    /// The window-min reservation for a usable reader ROW below the list
    /// (toolbar + a few lines of content) — the vertical sibling of
    /// `readerRoom`. The list-height drag clamps against it.
    static let readerRoomHeight: CGFloat = 220
    /// The window floor. NOT the sum of the three column minimums: macOS 26's
    /// split view cannot compress a live column (runtime ideal changes are
    /// ignored; external metric/frame writes get clobbered), so three-column
    /// fit is handled by AUTO-COLLAPSING the sidebar instead (RootView's
    /// reconcileSidebarForWidth). 1024 always fits the collapsed worst case:
    /// list at its 560 max + readerRoom + dividers = 942.
    static let windowMinWidth: CGFloat = 1024
}

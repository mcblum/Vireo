import SwiftUI
import AppKit

/// The drag-to-resize handle between two sibling panes. An AppKit view so the
/// resize cursor is a real cursor RECT — SwiftUI's `.onHover` + NSCursor
/// push/pop is unreliable next to the WKWebView reader (the 0.0.37
/// layout-saga lesson). Mount it as a zero-layout-width/-height overlay
/// straddling the panes' hairline divider, so the panes sit flush against it.
///
/// - `.width`: a vertical divider with the sized panel on the RIGHT — dragging
///   LEFT grows `value` (the assistant inspector, the template builder, the
///   compact list's date column).
/// - `.leadingWidth`: a vertical divider with the sized column on the LEFT —
///   dragging RIGHT grows `value` (the compact list's sender column).
/// - `.height`: a horizontal divider with the sized pane ABOVE — dragging DOWN
///   grows `value` (the message list over the reader in the bottom
///   reading-pane layout).
///
/// Writes the persisted value directly, clamped to `bounds`.
struct PaneResizeHandle: NSViewRepresentable {
    enum Dimension { case width, leadingWidth, height }

    let dimension: Dimension
    @Binding var value: Double
    let bounds: ClosedRange<CGFloat>

    init(_ dimension: Dimension, value: Binding<Double>, bounds: ClosedRange<CGFloat>) {
        self.dimension = dimension
        self._value = value
        self.bounds = bounds
    }

    /// The dragged value. `.width` and `.height` grow as the pointer moves
    /// toward the coordinate origin (left for `.width` — the panel is right of
    /// the divider; down for `.height` — AppKit's y grows upward and the pane
    /// is above it). `.leadingWidth` is the mirror: the column is LEFT of the
    /// divider, so it grows as the pointer moves away from the origin.
    static func dragged(anchorValue: CGFloat, anchorCoordinate: CGFloat,
                        coordinate: CGFloat, dimension: Dimension) -> CGFloat {
        let delta = coordinate - anchorCoordinate
        return dimension == .leadingWidth ? anchorValue + delta : anchorValue - delta
    }

    func makeNSView(context: Context) -> NSView { HandleView(dimension: dimension) }
    func updateNSView(_ nsView: NSView, context: Context) {
        guard let v = nsView as? HandleView else { return }
        v.readValue = { CGFloat(value) }
        v.writeValue = { value = Double(min(max($0, bounds.lowerBound), bounds.upperBound)) }
    }

    final class HandleView: NSView {
        let dimension: Dimension
        var readValue: (() -> CGFloat)?
        var writeValue: ((CGFloat) -> Void)?
        private var anchorCoordinate: CGFloat = 0
        private var anchorValue: CGFloat = 0

        init(dimension: Dimension) {
            self.dimension = dimension
            super.init(frame: .zero)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        private func coordinate(of e: NSEvent) -> CGFloat {
            dimension == .height ? e.locationInWindow.y : e.locationInWindow.x
        }
        override func resetCursorRects() {
            addCursorRect(bounds, cursor: dimension == .height ? .resizeUpDown : .resizeLeftRight)
        }
        override func mouseDown(with e: NSEvent) {
            anchorCoordinate = coordinate(of: e)
            anchorValue = readValue?() ?? 0
        }
        override func mouseDragged(with e: NSEvent) {
            writeValue?(PaneResizeHandle.dragged(anchorValue: anchorValue,
                                                 anchorCoordinate: anchorCoordinate,
                                                 coordinate: coordinate(of: e),
                                                 dimension: dimension))
        }
    }
}

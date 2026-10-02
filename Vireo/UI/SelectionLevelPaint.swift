import SwiftUI
import AppKit

/// THE drawing of a `ListSelectionLevel` — the accent wash plus (for `.active`)
/// the solid accent bar on the leading edge. One code path for every surface
/// that says "this is the selected one" in Vireo's own selection language:
/// the message list's `BrandSelectionRowView` and the `MenuPanel` rows (the
/// list header's View panel, 2026-10-02). Never eyeball a copy of these
/// pixels in SwiftUI shapes — call this, or mount `SelectionLevelBackground`.
extension ListSelectionLevel {
    /// The leading-edge bar's rect inside `bounds`, or nil when this level has
    /// no bar. Pure geometry (pinned by tests): full height, `Theme.selectionEdgeBarWidth`
    /// wide, flush with the leading (min-x) edge.
    func edgeBarRect(in bounds: CGRect) -> CGRect? {
        guard drawsEdgeBar else { return nil }
        var edge = bounds
        edge.size.width = min(Theme.selectionEdgeBarWidth, bounds.width)
        return edge
    }

    /// Paint this level into `bounds` with the current graphics context.
    /// `emphasized` = the hosting surface has keyboard focus (the stronger wash).
    func paint(in bounds: CGRect, emphasized: Bool) {
        guard self != .none else { return }
        let alpha = fillAlpha(emphasized: emphasized)
        if alpha > 0 {
            Theme.accentNSColor.withAlphaComponent(alpha).setFill()
            bounds.fill()
        }
        guard let edge = edgeBarRect(in: bounds) else { return }
        Theme.accentNSColor.setFill()
        edge.fill()
    }
}

/// SwiftUI host for `ListSelectionLevel.paint` — a full-bleed background that
/// draws the message list's selection treatment with the SAME AppKit code the
/// list's row view uses, so the two can't drift. Put it behind a row that runs
/// edge to edge; the bar lands on the row's leading edge.
struct SelectionLevelBackground: NSViewRepresentable {
    var level: ListSelectionLevel
    var emphasized: Bool = true

    func makeNSView(context: Context) -> PaintView {
        let v = PaintView()
        v.level = level
        v.emphasized = emphasized
        return v
    }

    func updateNSView(_ nsView: PaintView, context: Context) {
        nsView.level = level
        nsView.emphasized = emphasized
    }

    final class PaintView: NSView {
        var level: ListSelectionLevel = .none { didSet { if level != oldValue { needsDisplay = true } } }
        var emphasized = true { didSet { if emphasized != oldValue { needsDisplay = true } } }
        override var isOpaque: Bool { false }
        // Purely decorative: never steal a click from the row above it.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) { level.paint(in: bounds, emphasized: emphasized) }
        // Dynamic accent colour re-resolves on a light/dark switch.
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsDisplay = true
        }
    }
}

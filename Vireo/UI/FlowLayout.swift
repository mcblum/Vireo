import SwiftUI

/// Simple wrapping layout — lays children left-to-right, wrapping to new rows.
/// Used for recipient pills + the input field in the compose header.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    /// Opt-in for strips that host a width-aware child (a nested FlowLayout
    /// "field group" box, as in the chip strips): children are measured
    /// against the container's width — so a group wider than the whole row
    /// wraps internally instead of bleeding off the edge — and the layout
    /// reports the width it actually used (hugging its content) instead of
    /// claiming the full proposal. Off by default: a child that stretches
    /// under a width proposal must keep its ideal size (the compose header's
    /// text field would otherwise claim an entire row to itself).
    var fitsWidth = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(childProposal(width: maxWidth))
            if x + size.width > maxWidth, x > 0 {
                x = 0; y += rowHeight + spacing; rowHeight = 0
            }
            x += size.width + spacing
            usedWidth = max(usedWidth, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        if fitsWidth { return CGSize(width: usedWidth, height: y + rowHeight) }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for sub in subviews {
            let size = sub.sizeThatFits(childProposal(width: bounds.width))
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX; y += rowHeight + spacing; rowHeight = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }

    /// What children are measured with: their ideal size by default; the
    /// container's width under `fitsWidth`, so a nested wrapping child can
    /// adapt to the space it actually has.
    private func childProposal(width: CGFloat) -> ProposedViewSize {
        fitsWidth && width != .infinity
            ? ProposedViewSize(width: width, height: nil)
            : .unspecified
    }
}

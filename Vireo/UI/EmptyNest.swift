import SwiftUI

/// The **empty-nest empty state** — the message list's "nothing here" graphic,
/// so the list and the reader (which shows `BirdOnWireEmptyState`) never show
/// the same art side by side. A small line-art nest, centered in the pane,
/// with the message below it and an optional `detail` line under that.
///
/// Same drawing vocabulary as the brand bird: thin round-cap strokes in
/// `.secondary`. Decorative and non-interactive (Rule #0 n/a).
struct NestEmptyState: View {
    var message: String
    var detail: String? = nil

    /// NestArt is authored 448×280 — keep that aspect.
    private static let nestSize = CGSize(width: 96, height: 60)

    var body: some View {
        VStack(spacing: 14) {
            NestArt()
                .stroke(Color.secondary,
                        style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
                .frame(width: Self.nestSize.width, height: Self.nestSize.height)
            VStack(spacing: 4) {
                Text(message)
                    .font(Theme.body)
                    .foregroundStyle(.secondary)
                if let detail {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 300)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(detail.map { "\(message). \($0)" } ?? message)
    }
}

/// The nest, authored on a 448×280 grid (same idiom as `VireoBirdArt`'s
/// 1024-grid): an open rim ellipse, the bowl below it, a few woven strokes
/// across the bowl, and a stray twig end poking out each side.
private struct NestArt: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 448, sy = rect.height / 280
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }

        var p = Path()
        // Rim — the open top, a full ellipse so the emptiness is visible.
        p.addEllipse(in: CGRect(x: rect.minX + 74 * sx, y: rect.minY + 58 * sy,
                                width: 300 * sx, height: 60 * sy))
        // Bowl — from the rim's left edge down and around to its right edge.
        p.move(to: pt(74, 88))
        p.addCurve(to: pt(224, 232), control1: pt(86, 190), control2: pt(140, 232))
        p.addCurve(to: pt(374, 88), control1: pt(308, 232), control2: pt(362, 190))
        // Weave — short arcs following the bowl's curvature.
        p.move(to: pt(116, 150)); p.addQuadCurve(to: pt(208, 162), control: pt(160, 174))
        p.move(to: pt(232, 196)); p.addQuadCurve(to: pt(322, 166), control: pt(282, 200))
        p.move(to: pt(148, 192)); p.addQuadCurve(to: pt(226, 206), control: pt(186, 210))
        // Stray twig ends.
        p.move(to: pt(74, 88)); p.addLine(to: pt(28, 74))
        p.move(to: pt(374, 88)); p.addLine(to: pt(420, 102))
        return p
    }
}

import SwiftUI

/// The stroke-drawn check for small ceremonies (STYLEGUIDE ▸ Layout &
/// affordances): a moment the user just caused coming back as done — "Copied"
/// in the MCP connect snippet, a Send Later booking landing as a toast.
/// Decorative and non-interactive; NOT a status indicator — never mount it on
/// state the user didn't just change (motion is a response to the user's own
/// action, never ambient).
struct CheckmarkDraw: View {
    /// Flips false→true to draw the stroke on; back to false resets instantly
    /// (the un-draw is never animated — only the arrival is a ceremony).
    /// Mounting with `drawn` already true also draws — callers usually insert
    /// the view at the ceremony moment (`if copied { CheckmarkDraw(...) }`).
    var drawn: Bool
    var tint: Color = Theme.accent
    var lineWidth: CGFloat = 2
    /// Delay before the stroke starts — a check inside an ARRIVING container
    /// (the booking toast) draws after the container lands, or the two motions
    /// overlap and the draw reads as already-done.
    var delay: Double = 0

    @State private var progress: CGFloat = 0

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    var body: some View {
        CheckShape()
            .trim(from: 0, to: progress)
            .stroke(tint, style: StrokeStyle(lineWidth: lineWidth,
                                             lineCap: .round, lineJoin: .round))
            .onAppear { apply() }
            .onChange(of: drawn) { apply() }
    }

    private func apply() {
        if drawn {
            if reduceMotion { progress = 1 } else { withAnimation(Theme.draw.delay(delay)) { progress = 1 } }
        } else {
            progress = 0
        }
    }

    /// The check glyph as one continuous two-segment path, drawn in stroke
    /// order (short arm first, then the long sweep) so the trim reads as a
    /// pen stroke. Normalized to the shape's rect; callers size via `.frame`.
    struct CheckShape: Shape {
        func path(in rect: CGRect) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: rect.minX + 0.08 * rect.width,
                               y: rect.minY + 0.55 * rect.height))
            p.addLine(to: CGPoint(x: rect.minX + 0.36 * rect.width,
                                  y: rect.minY + 0.84 * rect.height))
            p.addLine(to: CGPoint(x: rect.minX + 0.92 * rect.width,
                                  y: rect.minY + 0.18 * rect.height))
            return p
        }
    }
}

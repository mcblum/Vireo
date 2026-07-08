import SwiftUI

/// The **bird-on-a-wire empty state** — Vireo's replacement for a bare
/// `ContentUnavailableView` on its own content surfaces. The brand bird
/// (perchless `VireoBirdMark`) sits on a thin horizontal wire with a little
/// speech bubble saying what's (not) here; an optional `detail` line sits
/// under the wire.
///
/// Decorative and non-interactive (Rule #0 n/a) with one easter egg: mousing
/// over the bird tints it accent and it does a small two-bounce hop —
/// suppressed when the system asks for reduced motion. Keep bubble copy short
/// and factual ("No messages"); the cuteness is the bird, not the writing.
struct BirdOnWireEmptyState: View {
    var message: String
    var detail: String? = nil

    @State private var hovering = false
    @State private var hop = 0

    /// Perchless art box is 448:392 — keep that aspect.
    private static let birdSize = CGSize(width: 42, height: 36.75)
    /// How far the wire's free end sticks out past the bird (a perch right at
    /// the end reads pinned, not perched).
    private static let birdInset: CGFloat = 26
    private static let bubbleGap: CGFloat = 5

    var body: some View {
        // The wire hangs in the bottom fifth of the pane and runs in from the
        // pane's RIGHT border; the bird perches near the free end, a third of
        // the pane out. Everything is placed off the wire's baseline (wireY).
        GeometryReader { geo in
            let wireY = geo.size.height * 4 / 5
            let birdX = geo.size.width * 2 / 3          // bird's leading edge — a third of the way out
            let wireStart = max(0, birdX - Self.birdInset)
            // Right-align the bubble so its tail tip lands on the beak (the
            // tail sits ~10pt in from the bubble's right edge; the beak is the
            // bird's right edge).
            let bubbleMaxX = birdX + Self.birdSize.width + 12
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(Color.secondary.opacity(0.35))
                    .frame(width: max(0, geo.size.width - wireStart), height: 1)
                    .offset(x: wireStart, y: wireY)
                bird
                    .offset(x: birdX, y: wireY - Self.birdSize.height)
                SpeechBubble(text: message)
                    .frame(width: max(0, bubbleMaxX),
                           height: max(0, wireY - Self.birdSize.height - Self.bubbleGap),
                           alignment: .bottomTrailing)
                if let detail {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(width: geo.size.width)
                        .offset(y: wireY + 14)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(detail.map { "\(message). \($0)" } ?? message)
    }

    private var bird: some View {
        VireoBirdMark(color: hovering ? Theme.accent : .secondary,
                      animated: false, weight: 0.9, perch: false)
            .frame(width: Self.birdSize.width, height: Self.birdSize.height)
            .keyframeAnimator(initialValue: 0.0, trigger: hop) { view, y in
                view.offset(y: y)
            } keyframes: { _ in
                KeyframeTrack(\.self) {
                    CubicKeyframe(-8, duration: 0.14)
                    CubicKeyframe(0, duration: 0.16)
                    CubicKeyframe(-4, duration: 0.11)
                    CubicKeyframe(0, duration: 0.14)
                }
            }
            .onHover { inside in
                hovering = inside
                guard inside,
                      !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                else { return }
                hop += 1
            }
    }
}

/// The bubble: a stroked rounded rect whose outline carries a small tail off
/// its bottom-right, pointing down at the bird's beak. Line-art like the bird.
private struct SpeechBubble: View {
    var text: String

    var body: some View {
        Text(text)
            .font(Theme.body)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 6 + BubbleShape.tailHeight)
            .background {
                BubbleShape().stroke(Color.secondary.opacity(0.35), lineWidth: 1)
            }
    }
}

/// One continuous outline (no overlapping strokes where the tail meets the
/// rect): rounded rect + tail, drawn clockwise from the top-left corner.
private struct BubbleShape: Shape {
    static let tailHeight: CGFloat = 7

    func path(in rect: CGRect) -> Path {
        let r = Theme.radius
        let bodyMaxY = rect.maxY - Self.tailHeight
        // Tail base on the bottom edge, tip leaning right toward the beak.
        let tailLeft = rect.maxX - 24
        let tailRight = rect.maxX - 14
        let tip = CGPoint(x: rect.maxX - 10, y: rect.maxY)

        var p = Path()
        p.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addArc(center: CGPoint(x: rect.maxX - r, y: rect.minY + r), radius: r,
                 startAngle: .degrees(-90), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX, y: bodyMaxY - r))
        p.addArc(center: CGPoint(x: rect.maxX - r, y: bodyMaxY - r), radius: r,
                 startAngle: .degrees(0), endAngle: .degrees(90), clockwise: false)
        p.addLine(to: CGPoint(x: tailRight, y: bodyMaxY))
        p.addLine(to: tip)
        p.addLine(to: CGPoint(x: tailLeft, y: bodyMaxY))
        p.addLine(to: CGPoint(x: rect.minX + r, y: bodyMaxY))
        p.addArc(center: CGPoint(x: rect.minX + r, y: bodyMaxY - r), radius: r,
                 startAngle: .degrees(90), endAngle: .degrees(180), clockwise: false)
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addArc(center: CGPoint(x: rect.minX + r, y: rect.minY + r), radius: r,
                 startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.closeSubpath()
        return p
    }
}

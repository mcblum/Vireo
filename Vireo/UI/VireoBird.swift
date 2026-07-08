import SwiftUI
import AppKit

/// The brand bird — the app icon's white line-art vireo (Packaging/make-icon.swift)
/// redrawn as vector paths so it can animate. The looping animation traces the bird
/// on as one continuous stroke (body → wing → coverts → legs → twig → leaf, with the
/// beak/eye fading in mid-trace), holds, fades, and repeats.
///
/// Implementation is Core Animation (`CAShapeLayer.strokeEnd`), NOT a SwiftUI
/// TimelineView/Canvas, on purpose: CA animations run in the render server, out of
/// process, so the draw-on stays smooth while the app's main thread is slammed —
/// which at launch (window creation, first notmuch query, WKWebView warm-up) it is.
/// A main-thread-driven Canvas visibly stuttered exactly when this is shown most.
///
/// Scales to any frame (keep it roughly 458:406) and takes any color: white on the
/// launch overlay's gradient, `Theme.accent` on app surfaces. `animated: false`
/// renders the finished mark statically. Non-interactive — purely decorative, so
/// Rule #0 doesn't apply.
struct VireoBirdMark: NSViewRepresentable {
    var color: Color = .white
    var animated = true
    /// Stroke-weight multiplier on the icon's native line weight. 1 = the icon's
    /// chunky-at-small-sizes weight; <1 reads lighter/more minimal at large sizes
    /// (the launch overlay uses 0.55).
    var weight: CGFloat = 1
    /// Include the twig + leaf under the bird. `false` = just the bird, in a
    /// tighter box whose bottom edge is its feet — so a layout can perch it on
    /// its own rule ("bird on a wire", see `BirdOnWireEmptyState`). Keep the
    /// aspect ~448:392 for the perchless bird.
    var perch = true

    func makeNSView(context: Context) -> VireoBirdLayerView { VireoBirdLayerView() }

    func updateNSView(_ view: VireoBirdLayerView, context: Context) {
        view.apply(color: NSColor(color), weight: weight, animated: animated, perch: perch)
    }
}

/// Layer-backed host: one CAShapeLayer for everything stroked (a single combined
/// path, so `strokeEnd` traces the elements in authoring order with pacing
/// proportional to their length) and one for the fills (beak + eye), which fade in
/// while the trace passes the head.
final class VireoBirdLayerView: NSView {
    private let container = CALayer()
    private let strokeLayer = CAShapeLayer()
    private let fillLayer = CAShapeLayer()
    private var isAnimated = false
    private var lineWeight: CGFloat = 1
    private var hasPerch = true

    // Cycle timing (seconds). One full cycle = draw + hold + fade + gap.
    private static let drawTime = 1.6
    private static let holdTime = 1.1
    private static let fadeTime = 0.45
    private static let gapTime = 0.25
    private static let cycleTime = drawTime + holdTime + fadeTime + gapTime
    /// Where in the draw the beak/eye fade in (fractions of the draw, ≈ when the
    /// trace finishes the head region).
    private static let faceWindow = (start: 0.58, end: 0.72)

    init() {
        super.init(frame: .zero)
        wantsLayer = true

        container.bounds = VireoBirdArt.box(perch: true)
        strokeLayer.path = VireoBirdArt.strokedPath(perch: true)
        strokeLayer.fillColor = nil
        strokeLayer.lineCap = .round
        strokeLayer.lineJoin = .round
        fillLayer.path = VireoBirdArt.filledPath
        fillLayer.strokeColor = nil
        container.addSublayer(strokeLayer)
        container.addSublayer(fillLayer)
        layer!.addSublayer(container)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private var currentColor: NSColor = .secondaryLabelColor

    func apply(color: NSColor, weight: CGFloat, animated: Bool, perch: Bool = true) {
        currentColor = color
        applyResolvedColors()
        strokeLayer.lineWidth = VireoBirdArt.strokeWidth * weight
        if perch != hasPerch {
            hasPerch = perch
            strokeLayer.path = VireoBirdArt.strokedPath(perch: perch)
            container.bounds = VireoBirdArt.box(perch: perch)
            needsLayout = true
        }
        if animated != isAnimated {
            isAnimated = animated
            installAnimations()
        }
    }

    /// CAShapeLayer takes a CGColor — a snapshot, not a dynamic color. A
    /// semantic color (.secondary, Theme.accent) resolved outside the view's
    /// appearance context freezes at whatever appearance was ambient (the bird
    /// vanished white-on-white in light mode once the Appearance override
    /// landed). Resolve against effectiveAppearance, and re-resolve on change.
    private func applyResolvedColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            strokeLayer.strokeColor = currentColor.cgColor
            fillLayer.fillColor = currentColor.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyResolvedColors()
    }

    /// Fit + center the art box in the view, flipped: the art is authored with a
    /// top-left origin (SwiftUI-style), macOS layer space grows upward, and the
    /// negative y-scale flips about the box center so it comes out upright.
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let k = min(bounds.width / container.bounds.width, bounds.height / container.bounds.height)
        container.position = CGPoint(x: bounds.midX, y: bounds.midY)
        container.transform = CATransform3DMakeScale(k, -k, 1)
        CATransaction.commit()
    }

    /// (Re)attach on window entry — layers dropped from the render tree lose their
    /// animations, so a re-shown view must re-install.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { installAnimations() }
    }

    private func installAnimations() {
        strokeLayer.removeAllAnimations()
        fillLayer.removeAllAnimations()
        guard isAnimated, window != nil else { return }

        let T = Self.cycleTime
        // Model values are the finished mark; the animations repeat over them.
        strokeLayer.strokeEnd = 1

        // Trace on (ease-OUT: the stroke moves immediately — an ease-in start reads
        // as the animation not starting), then hold while fully drawn.
        let trace = CAKeyframeAnimation(keyPath: "strokeEnd")
        trace.values = [0, 1, 1]
        trace.keyTimes = [0, NSNumber(value: Self.drawTime / T), 1]
        trace.timingFunctions = [CAMediaTimingFunction(name: .easeOut),
                                 CAMediaTimingFunction(name: .linear)]

        // Whole-mark fade between cycles.
        let holdEnd = (Self.drawTime + Self.holdTime) / T
        let fadeEnd = (Self.drawTime + Self.holdTime + Self.fadeTime) / T
        let strokeFade = CAKeyframeAnimation(keyPath: "opacity")
        strokeFade.values = [1, 1, 0, 0]
        strokeFade.keyTimes = [0, NSNumber(value: holdEnd), NSNumber(value: fadeEnd), 1]

        let strokeGroup = CAAnimationGroup()
        strokeGroup.animations = [trace, strokeFade]
        strokeGroup.duration = T
        strokeGroup.repeatCount = .greatestFiniteMagnitude
        strokeLayer.add(strokeGroup, forKey: "cycle")

        // Beak + eye: in as the trace passes the head, out with everything else.
        let faceIn = NSNumber(value: Self.faceWindow.start * Self.drawTime / T)
        let faceOn = NSNumber(value: Self.faceWindow.end * Self.drawTime / T)
        let fillFade = CAKeyframeAnimation(keyPath: "opacity")
        fillFade.values = [0, 0, 1, 1, 0, 0]
        fillFade.keyTimes = [0, faceIn, faceOn, NSNumber(value: holdEnd), NSNumber(value: fadeEnd), 1]
        fillFade.duration = T
        fillFade.repeatCount = .greatestFiniteMagnitude
        fillLayer.add(fillFade, forKey: "cycle")
    }
}

/// The icon's artwork, verbatim from Packaging/make-icon.swift — same 1024-grid
/// coordinates, y-flipped to a top-left origin (y' = 1024 − y). If the icon drawing
/// changes, re-derive these the same way so the mark and the icon stay twins.
private enum VireoBirdArt {
    /// Content bounding box on the flipped grid (artwork + a little breathing room).
    /// The perchless box is tighter: its bottom edge IS the feet (leg ends at
    /// y 680/692), so outside layouts can rest the bird on their own rule.
    static func box(perch: Bool) -> CGRect {
        perch ? CGRect(x: 292, y: 304, width: 458, height: 406)
              : CGRect(x: 288, y: 300, width: 448, height: 392)
    }
    /// The icon's stroke weight, on the same grid.
    static let strokeWidth: CGFloat = 32

    /// Everything stroked, as ONE path — `strokeEnd` traces subpaths in this order:
    /// body outline, wing, coverts, legs, then (if `perch`) twig and leaf.
    static func strokedPath(perch: Bool) -> CGPath {
        let p = CGMutablePath()
        // Body + head + tail as one smooth outline (perched, facing right).
        p.move(to: CGPoint(x: 636, y: 324))                                                            // crown top
        p.addCurve(to: CGPoint(x: 516, y: 370), control1: CGPoint(x: 584, y: 312), control2: CGPoint(x: 540, y: 334))  // nape
        p.addCurve(to: CGPoint(x: 322, y: 572), control1: CGPoint(x: 452, y: 412), control2: CGPoint(x: 372, y: 504))  // back / mantle
        p.addCurve(to: CGPoint(x: 300, y: 594), control1: CGPoint(x: 312, y: 580), control2: CGPoint(x: 304, y: 588))  // upper tail edge
        p.addCurve(to: CGPoint(x: 452, y: 554), control1: CGPoint(x: 346, y: 572), control2: CGPoint(x: 404, y: 558))  // tail underside → vent
        p.addCurve(to: CGPoint(x: 560, y: 512), control1: CGPoint(x: 498, y: 550), control2: CGPoint(x: 534, y: 538))  // round belly
        p.addCurve(to: CGPoint(x: 632, y: 412), control1: CGPoint(x: 596, y: 484), control2: CGPoint(x: 620, y: 450))  // breast → throat
        p.addCurve(to: CGPoint(x: 672, y: 376), control1: CGPoint(x: 642, y: 398), control2: CGPoint(x: 656, y: 386))  // chin
        p.addCurve(to: CGPoint(x: 636, y: 324), control1: CGPoint(x: 704, y: 358), control2: CGPoint(x: 682, y: 334))  // face → crown
        // Folded-wing curve on the flank, then two short covert lines.
        p.move(to: CGPoint(x: 560, y: 424))
        p.addCurve(to: CGPoint(x: 396, y: 518), control1: CGPoint(x: 496, y: 434), control2: CGPoint(x: 436, y: 484))
        p.move(to: CGPoint(x: 540, y: 458)); p.addLine(to: CGPoint(x: 452, y: 496))
        p.move(to: CGPoint(x: 556, y: 492)); p.addLine(to: CGPoint(x: 496, y: 518))
        // Legs from the belly down to the twig.
        p.move(to: CGPoint(x: 470, y: 572)); p.addLine(to: CGPoint(x: 466, y: 680))
        p.move(to: CGPoint(x: 536, y: 572)); p.addLine(to: CGPoint(x: 540, y: 692))
        // The perch, gently diagonal, with a small leaf off it.
        if perch {
            p.move(to: CGPoint(x: 300, y: 672)); p.addLine(to: CGPoint(x: 742, y: 702))
            p.move(to: CGPoint(x: 648, y: 694))
            p.addCurve(to: CGPoint(x: 726, y: 652), control1: CGPoint(x: 680, y: 674), control2: CGPoint(x: 706, y: 658))
            p.addCurve(to: CGPoint(x: 648, y: 694), control1: CGPoint(x: 700, y: 692), control2: CGPoint(x: 668, y: 702))
        }
        return p
    }

    /// Everything filled: the short wedge beak + the eye dot.
    static let filledPath: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 664, y: 378))
        p.addLine(to: CGPoint(x: 716, y: 398))
        p.addLine(to: CGPoint(x: 662, y: 414))
        p.closeSubpath()
        p.addEllipse(in: CGRect(x: 612 - 15, y: 388 - 15, width: 30, height: 30))
        return p
    }()
}

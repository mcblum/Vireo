import AppKit

// Vireo app icon — a subtle purple gradient with a minimal white line-art vireo
// (a small, plump, short-billed songbird) perched on a twig. Vector-drawn, so it
// renders crisply at every macOS icon size. Run from the repo root with
// `swift Packaging/make-icon.swift`; it writes every size straight into the asset
// catalog (and a 1024 proof to /tmp).

let sizes: [Int] = [16, 32, 64, 128, 256, 512, 1024]
let assetDir = "Vireo/Assets.xcassets/AppIcon.appiconset"

/// Draw the whole icon into `ctx`, scaled to an `S`×`S` canvas. All coordinates are
/// authored on a 1024 grid and multiplied by k, so one routine serves every size.
func drawIcon(_ ctx: CGContext, _ S: CGFloat) {
    let k = S / 1024
    func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * k, y: y * k) }
    func L(_ w: CGFloat) -> CGFloat { max(w * k, 0.5) }

    // macOS-style rounded-rect body with a small margin.
    let margin: CGFloat = 92 * k
    let rect = CGRect(x: margin, y: margin, width: S - 2*margin, height: S - 2*margin)
    let radius = (S - 2*margin) * 0.2237
    let body = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Subtle purple gradient (top lavender → deeper violet — close in value so it reads calm).
    ctx.saveGState()
    ctx.addPath(body); ctx.clip()
    let top = NSColor(srgbRed: 0.66, green: 0.58, blue: 0.88, alpha: 1)
    let bot = NSColor(srgbRed: 0.47, green: 0.38, blue: 0.74, alpha: 1)
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                          colors: [top.cgColor, bot.cgColor] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: S), end: CGPoint(x: 0, y: 0), options: [])
    ctx.restoreGState()

    // White line-art, single weight, rounded joints.
    ctx.saveGState()
    ctx.setStrokeColor(NSColor.white.cgColor)
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.setLineCap(.round); ctx.setLineJoin(.round)
    let stroke = L(32)   // a touch bold so the line still reads at 16–32px
    ctx.setLineWidth(stroke)

    // --- Perch (twig), gently diagonal under the bird.
    ctx.move(to: P(300, 352)); ctx.addLine(to: P(742, 322))
    ctx.strokePath()
    // A small leaf off the twig.
    let leaf = CGMutablePath()
    leaf.move(to: P(648, 330))
    leaf.addCurve(to: P(726, 372), control1: P(680, 350), control2: P(706, 366))
    leaf.addCurve(to: P(648, 330), control1: P(700, 332), control2: P(668, 322))
    ctx.addPath(leaf); ctx.strokePath()

    // --- Legs from the belly down to the twig.
    ctx.move(to: P(470, 452)); ctx.addLine(to: P(466, 344))
    ctx.move(to: P(536, 452)); ctx.addLine(to: P(540, 332))
    ctx.strokePath()

    // --- Body + head + tail as one smooth closed outline (perched, facing right).
    let bird = CGMutablePath()
    bird.move(to: P(636, 700))                                                      // crown top
    bird.addCurve(to: P(516, 654), control1: P(584, 712), control2: P(540, 690))    // nape
    bird.addCurve(to: P(322, 452), control1: P(452, 612), control2: P(372, 520))    // back / mantle
    bird.addCurve(to: P(300, 430), control1: P(312, 444), control2: P(304, 436))    // upper tail edge
    bird.addCurve(to: P(452, 470), control1: P(346, 452), control2: P(404, 466))    // tail underside → vent
    bird.addCurve(to: P(560, 512), control1: P(498, 474), control2: P(534, 486))    // round belly
    bird.addCurve(to: P(632, 612), control1: P(596, 540), control2: P(620, 574))    // breast → throat
    bird.addCurve(to: P(672, 648), control1: P(642, 626), control2: P(656, 638))    // chin
    bird.addCurve(to: P(636, 700), control1: P(704, 666), control2: P(682, 690))    // face → crown
    ctx.addPath(bird); ctx.strokePath()

    // --- Beak: a short wedge pointing right (filled).
    let beak = CGMutablePath()
    beak.move(to: P(664, 646))
    beak.addLine(to: P(716, 626))
    beak.addLine(to: P(662, 610))
    beak.closeSubpath()
    ctx.addPath(beak); ctx.fillPath()

    // --- Eye: filled dot.
    let eyeR = 15 * k
    ctx.fillEllipse(in: CGRect(x: 612*k - eyeR, y: 636*k - eyeR, width: 2*eyeR, height: 2*eyeR))

    // --- Wing: a folded-wing curve on the flank, with two short covert lines.
    let wing = CGMutablePath()
    wing.move(to: P(560, 600))
    wing.addCurve(to: P(396, 506), control1: P(496, 590), control2: P(436, 540))
    ctx.addPath(wing)
    ctx.move(to: P(540, 566)); ctx.addLine(to: P(452, 528))
    ctx.move(to: P(556, 532)); ctx.addLine(to: P(496, 506))
    ctx.strokePath()

    ctx.restoreGState()
}

/// Render the icon at one pixel size and return PNG data.
func renderPNG(_ size: Int) -> Data {
    let S = CGFloat(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                              isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    drawIcon(NSGraphicsContext.current!.cgContext, S)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for s in sizes {
    let data = renderPNG(s)
    let name = "icon_\(s).png"
    try! data.write(to: URL(fileURLWithPath: "\(assetDir)/\(name)"))
    print("wrote \(assetDir)/\(name) (\(s)x\(s))")
}
// A standalone proof for quick eyeballing.
try! renderPNG(1024).write(to: URL(fileURLWithPath: "/tmp/vireo-icon-1024.png"))
print("wrote /tmp/vireo-icon-1024.png")

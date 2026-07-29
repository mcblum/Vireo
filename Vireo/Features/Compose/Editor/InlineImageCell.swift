import AppKit

/// Draws an inline body image, plus its selection ring and corner grabs when it
/// is the current selection.
///
/// A plain `NSTextAttachment.image` has no selection affordance at all: the
/// system highlight paints *behind* the glyph, so an opaque image swallows it
/// and a selected image looks identical to an unselected one. This cell paints
/// the chrome on top instead, which is what makes the image feel like an object
/// you can grab rather than an invisible character.
///
/// Hit-testing and the drag loop live in `PMDropTextView` — the cell only
/// draws. Selection is read from the text view rather than mirrored here, so
/// there is no second copy of the truth to keep in sync.
final class InlineImageCell: NSTextAttachmentCell {

    /// Laid-out size in points. The text view mutates this live during a corner
    /// drag; `cellSize()` is what the layout manager asks for, so changing it
    /// and invalidating layout is the whole resize.
    var displaySize: CGSize

    /// Shown in a pill over the image while a corner drag is in flight.
    var liveSizeLabel: String?

    /// Pixel size of the underlying bytes — the aspect source of truth.
    private(set) var naturalSize: CGSize

    init(image: NSImage, displaySize: CGSize, naturalSize: CGSize) {
        self.displaySize = displaySize
        self.naturalSize = naturalSize
        super.init(imageCell: image)
    }

    // MARK: - Coding

    /// DraftStore persists draft bodies as keyed archives, and NSTextAttachment
    /// archives its cell — so this class MUST round-trip through NSCoding. The
    /// first cut had a fatalError stub here, which made merely REOPENING a
    /// draft containing an image a crash at unarchive time.
    private static let displaySizeKey = "vireo.displaySize"
    private static let naturalSizeKey = "vireo.naturalSize"

    required init(coder: NSCoder) {
        displaySize = coder.decodeSize(forKey: Self.displaySizeKey)
        naturalSize = coder.decodeSize(forKey: Self.naturalSizeKey)
        super.init(coder: coder)
        // Archives written before these keys existed decode as .zero — recover
        // both from the image the superclass carried (dpi-aware points).
        if let image, naturalSize == .zero {
            naturalSize = image.size
        }
        if displaySize == .zero {
            let width = InlineImageSizing.clamp(naturalSize.width,
                                                naturalWidth: naturalSize.width, containerWidth: 0)
            displaySize = InlineImageSizing.displaySize(forWidth: min(width, InlineImageSizing.insertMaxWidth),
                                                        naturalSize: naturalSize)
        }
    }

    override func encode(with coder: NSCoder) {
        super.encode(with: coder)
        coder.encode(displaySize, forKey: Self.displaySizeKey)
        coder.encode(naturalSize, forKey: Self.naturalSizeKey)
    }

    // MARK: - Metrics

    override func cellSize() -> NSSize { displaySize }

    /// Sit the image on the text baseline with a couple of points of descender,
    /// so a line that is just an image doesn't ride high against its neighbours.
    override func cellBaselineOffset() -> NSPoint { NSPoint(x: 0, y: -3) }

    // MARK: - Drawing

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?,
                       characterIndex charIndex: Int, layoutManager: NSLayoutManager) {
        drawImage(in: cellFrame)
        guard isSelected(charIndex, in: layoutManager) else { return }
        drawSelectionChrome(in: cellFrame)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        drawImage(in: cellFrame)
    }

    private func drawImage(in frame: NSRect) {
        image?.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1,
                    respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
    }

    private func drawSelectionChrome(in frame: NSRect) {
        let accent = Theme.accentNSColor

        let ring = NSBezierPath(roundedRect: frame.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3)
        ring.lineWidth = 2
        accent.setStroke()
        ring.stroke()

        for corner in InlineImageSizing.Corner.allCases {
            let box = NSBezierPath(rect: InlineImageSizing.handleRect(corner, in: frame))
            NSColor.white.setFill()
            box.fill()
            accent.setStroke()
            box.lineWidth = 1.5
            box.stroke()
        }

        if let label = liveSizeLabel { drawSizePill(label, in: frame, accent: accent) }
    }

    private func drawSizePill(_ label: String, in frame: NSRect, accent: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let text = label as NSString
        let size = text.size(withAttributes: attrs)
        let pill = NSRect(x: frame.midX - size.width / 2 - 7,
                          y: frame.midY - size.height / 2 - 3,
                          width: size.width + 14, height: size.height + 6)
        accent.withAlphaComponent(0.92).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        text.draw(at: NSPoint(x: pill.minX + 7, y: pill.minY + 3), withAttributes: attrs)
    }

    // MARK: - Selection

    /// True when this attachment's own character is exactly what's selected.
    private func isSelected(_ charIndex: Int, in layoutManager: NSLayoutManager) -> Bool {
        guard let tv = layoutManager.firstTextView else { return false }
        let sel = tv.selectedRange()
        return sel.length == 1 && sel.location == charIndex
    }
}

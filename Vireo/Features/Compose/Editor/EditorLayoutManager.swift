import AppKit

/// Paints per-block decorations that character/paragraph attributes can't express:
/// the full-width rounded chip behind a code block, and the accent bar to the left
/// of a quote. Both need one contiguous shape spanning every line in the block, so
/// they're drawn here behind the glyphs rather than as text attributes.
final class EditorLayoutManager: NSLayoutManager {

    // Code chip geometry.
    private let chipHorizontalMargin: CGFloat = 4
    private let chipVerticalPadding: CGFloat = 6
    private let chipCornerRadius: CGFloat = 7

    // Quote bar geometry.
    private let quoteBarX: CGFloat = 7
    private let quoteBarWidth: CGFloat = 3

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let container = textContainers.first else { return }
        let shown = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)

        enumerateRuns(of: .codeBlock, intersecting: shown) { run in
            paintCodeChip(for: run, container: container, origin: origin)
        }
        enumerateRuns(of: .quote, intersecting: shown) { run in
            paintQuoteBar(for: run, container: container, origin: origin)
        }
        paintAutoVarWashes(intersecting: shown, container: container, origin: origin)
    }

    /// A soft accent wash behind each LIVE auto-variable run (0.0.55) — the
    /// "this text is still a variable" tell. Inline runs can wrap, so the wash
    /// uses per-line enclosing rects rather than one bounding box.
    private func paintAutoVarWashes(intersecting shown: NSRange,
                                    container: NSTextContainer, origin: NSPoint) {
        guard let ts = textStorage, ts.length > 0 else { return }
        ts.enumerateAttribute(.pmAutoVar, in: NSRange(location: 0, length: ts.length)) { value, range, _ in
            guard value is PMAutoVar,
                  shown.length == 0 || NSIntersectionRange(range, shown).length > 0 else { return }
            let glyphs = glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            enumerateEnclosingRects(forGlyphRange: glyphs,
                                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                    in: container) { rect, _ in
                let r = rect.insetBy(dx: -2, dy: 1).offsetBy(dx: origin.x, dy: origin.y)
                NSColor(Theme.accent).withAlphaComponent(0.12).setFill()
                NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4).fill()
            }
        }
    }

    // MARK: - Run enumeration

    /// Invoke `draw` once per maximal contiguous run of paragraphs whose block is
    /// `block` and which intersects the shown range.
    private func enumerateRuns(of block: BlockStyle, intersecting shown: NSRange, _ draw: (NSRange) -> Void) {
        guard let ts = textStorage else { return }
        let full = ts.string as NSString
        var loc = 0
        while loc < full.length {
            let para = full.paragraphRange(for: NSRange(location: loc, length: 0))
            guard para.length > 0, blockAt(ts, para.location) == block else {
                loc = para.location + max(para.length, 1); continue
            }
            var runEnd = para.location + para.length
            while runEnd < full.length {
                let next = full.paragraphRange(for: NSRange(location: runEnd, length: 0))
                if blockAt(ts, next.location) == block { runEnd = next.location + next.length } else { break }
            }
            let run = NSRange(location: para.location, length: runEnd - para.location)
            if shown.length == 0 || NSIntersectionRange(run, shown).length > 0 { draw(run) }
            loc = max(runEnd, loc + 1)
        }
    }

    private func blockAt(_ ts: NSTextStorage, _ index: Int) -> BlockStyle? {
        guard index < ts.length else { return nil }
        return (ts.attribute(.pmBlock, at: index, effectiveRange: nil) as? String).flatMap(BlockStyle.init)
    }

    /// Vertical span of the run's actual text, from the first to the last *content*
    /// glyph. Uses line-fragment *used* rects (not `boundingRect`, which pads with
    /// trailing line spacing and — for a range ending in a newline — bleeds onto the
    /// following empty line). Returns (top, bottom) in container coordinates.
    private func textSpan(_ charRange: NSRange) -> (top: CGFloat, bottom: CGFloat)? {
        guard let ts = textStorage else { return nil }
        let full = ts.string as NSString
        var last = NSMaxRange(charRange) - 1
        while last > charRange.location, full.character(at: last) == 0x0A { last -= 1 }   // drop trailing \n
        guard last >= charRange.location else { return nil }
        let topRect = lineFragmentUsedRect(forGlyphAt: glyphIndexForCharacter(at: charRange.location), effectiveRange: nil)
        let botRect = lineFragmentUsedRect(forGlyphAt: glyphIndexForCharacter(at: last), effectiveRange: nil)
        return (topRect.minY, botRect.maxY)
    }

    // MARK: - Decorations

    private func paintCodeChip(for charRange: NSRange, container: NSTextContainer, origin: NSPoint) {
        guard let span = textSpan(charRange) else { return }
        let rect = NSRect(
            x: chipHorizontalMargin,
            y: span.top - chipVerticalPadding,
            width: container.size.width - chipHorizontalMargin * 2,
            height: (span.bottom - span.top) + chipVerticalPadding * 2
        ).offsetBy(dx: origin.x, dy: origin.y)
        EditorColor.codeBlockBackground.setFill()
        NSBezierPath(roundedRect: rect, xRadius: chipCornerRadius, yRadius: chipCornerRadius).fill()
    }

    private func paintQuoteBar(for charRange: NSRange, container: NSTextContainer, origin: NSPoint) {
        guard let span = textSpan(charRange) else { return }
        let rect = NSRect(x: quoteBarX, y: span.top, width: quoteBarWidth, height: span.bottom - span.top)
            .offsetBy(dx: origin.x, dy: origin.y)
        EditorColor.quoteBar.setFill()
        NSBezierPath(roundedRect: rect, xRadius: quoteBarWidth / 2, yRadius: quoteBarWidth / 2).fill()
    }
}

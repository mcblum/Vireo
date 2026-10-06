import AppKit

/// Plain text in the composer (0.0.86): Paste without Formatting and Remove
/// Formatting. Pure transforms over attributed strings — the controller does
/// the one text-storage replacement (so ⌘Z restores the original in one step)
/// and the tests exercise these directly.
enum PlainFormatting {

    /// The inline vocabulary Remove Formatting clears (InlineStyle, by key).
    /// Fonts and colors are re-based separately; attachments (inline images)
    /// and live auto-variables are content, not formatting, and are kept.
    static let inlineKeys: [NSAttributedString.Key] = [
        .link, .underlineStyle, .strikethroughStyle, .pmCode, .backgroundColor,
    ]

    /// Attributes for text pasted without formatting: the caret's BLOCK (a
    /// paste into a list item or heading joins it) with every inline style
    /// dropped — no bold or italic carried over from the text before the caret.
    static func pasteAttributes(from typing: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        let block = (typing[.pmBlock] as? String).flatMap(BlockStyle.init) ?? .body
        var attrs = typing
        for key in inlineKeys + [.attachment, .pmInlineImage, .pmAutoVar] { attrs[key] = nil }
        attrs[.font] = block.baseFont
        attrs[.foregroundColor] = block.textColor
        return attrs
    }

    /// Pasteboard text with Windows/old-Mac line endings made "\n".
    static func normalizedLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// Remove Formatting over `selection`, returned as one replacement.
    ///
    /// - Selected characters lose every inline style (bold, italic, underline,
    ///   strikethrough, code, links) and take the body font and color.
    /// - Every paragraph the selection touches becomes a body paragraph:
    ///   headings, quotes, fine print, code blocks and lists all go, list
    ///   markers ("•\t", "3.\t") included. Characters outside the selection
    ///   keep their own bold/italic, re-based to the body size (as `setBlock`
    ///   does), so partly-selected paragraphs don't leave a heading-sized tail.
    ///
    /// `span` is the range to replace (the touched paragraphs); `selection` is
    /// the selected text's new range in the edited document.
    static func removingFormatting(from text: NSAttributedString, in selection: NSRange)
        -> (span: NSRange, replacement: NSAttributedString, selection: NSRange) {
        let span = (text.string as NSString).paragraphRange(for: selection)
        let out = NSMutableAttributedString(attributedString: text.attributedSubstring(from: span))
        var selStart = selection.location - span.location
        var selEnd = selStart + selection.length

        // Markers first (they're found by the paragraph's block), last to first
        // so earlier offsets stay valid.
        for para in paragraphs(in: out).reversed() where isList(out, para) {
            let line = (out.string as NSString).substring(with: para)
            guard let marker = ListMarker.parse(line) else { continue }
            out.deleteCharacters(in: NSRange(location: para.location, length: marker.length))
            selStart = shifted(selStart, removing: para.location, length: marker.length)
            selEnd = shifted(selEnd, removing: para.location, length: marker.length)
        }

        let all = NSRange(location: 0, length: out.length)
        let selected = NSRange(location: selStart, length: max(0, selEnd - selStart))
        rebaseFonts(out, outside: selected)
        for key in inlineKeys { out.removeAttribute(key, range: selected) }
        out.addAttribute(.font, value: EditorFont.body, range: selected)
        out.addAttribute(.paragraphStyle, value: BlockStyle.body.paragraphStyle(), range: all)
        out.addAttribute(.pmBlock, value: BlockStyle.body.rawValue, range: all)
        out.removeAttribute(.pmListLevel, range: all)
        // Body color everywhere but the links that survive (outside the selection).
        out.enumerateAttribute(.link, in: all) { link, run, _ in
            if link == nil { out.addAttribute(.foregroundColor, value: NSColor.labelColor, range: run) }
        }
        return (span, out,
                NSRange(location: span.location + selected.location, length: selected.length))
    }

    // MARK: - Helpers

    private static func paragraphs(in s: NSAttributedString) -> [NSRange] {
        let ns = s.string as NSString
        var out: [NSRange] = []
        var location = 0
        while location < ns.length {
            let para = ns.paragraphRange(for: NSRange(location: location, length: 0))
            out.append(para)
            location = NSMaxRange(para)
        }
        return out
    }

    private static func isList(_ s: NSAttributedString, _ para: NSRange) -> Bool {
        guard para.length > 0 else { return false }
        let raw = s.attribute(.pmBlock, at: para.location, effectiveRange: nil) as? String
        return raw == BlockStyle.bulletList.rawValue || raw == BlockStyle.numberedList.rawValue
    }

    /// Where offset `x` lands after `length` characters at `start` are deleted.
    private static func shifted(_ x: Int, removing start: Int, length: Int) -> Int {
        if x <= start { return x }
        return max(start, x - length)
    }

    /// Body-size fonts outside the selection, keeping bold/italic; inline code
    /// keeps its monospace.
    private static func rebaseFonts(_ s: NSMutableAttributedString, outside selected: NSRange) {
        let fm = NSFontManager.shared
        s.enumerateAttributes(in: NSRange(location: 0, length: s.length)) { attrs, run, _ in
            guard NSIntersectionRange(run, selected).length < run.length,
                  attrs[.pmCode] == nil else { return }
            let traits = (attrs[.font] as? NSFont).map { fm.traits(of: $0) } ?? []
            var font = EditorFont.body
            if traits.contains(.boldFontMask) { font = fm.convert(font, toHaveTrait: .boldFontMask) }
            if traits.contains(.italicFontMask) { font = fm.convert(font, toHaveTrait: .italicFontMask) }
            s.addAttribute(.font, value: font, range: run)
        }
    }
}

import AppKit
#if canImport(SwiftSoup)
import SwiftSoup
#endif

/// The serializer's inverse (0.0.39 draft polish): HTML → the editor's
/// NSAttributedString, so a draft synced back DOWN from the server resumes
/// with its formatting instead of degrading to plain text.
///
/// Tolerant by design: it round-trips `RichTextSerializer`'s own minimal
/// vocabulary exactly (div/h1/h2/blockquote/pre+code/ul/ol/li, strong/em/u/s/
/// code/a/br/img-cid), and maps FOREIGN drafts (another client's HTML) into
/// the nearest allowed construct — unknown tags contribute their text, block
/// containers become body paragraphs. Everything else in the constrained
/// format set stays representable, which is the point of having one.
enum RichTextDeserializer {

    /// Inline images arrive as `<img src="cid:…">`; the caller resolves the
    /// bytes for a cid (from the message's MIME parts). Return nil to drop the
    /// image (its part is missing) — the surrounding text still deserializes.
    typealias InlineImageResolver = (_ cid: String) -> PMInlineImage?

    /// True when this build can actually parse HTML (SwiftSoup present).
    /// Callers fall back to the historical plain-text path otherwise.
    static var isAvailable: Bool {
        #if canImport(SwiftSoup)
        return true
        #else
        return false
        #endif
    }

    static func attributedString(fromHTML html: String,
                                 inlineImage: @escaping InlineImageResolver = { _ in nil }) -> NSAttributedString? {
        #if canImport(SwiftSoup)
        let out: NSMutableAttributedString? = HTMLGate.locked {
            guard let doc = try? SwiftSoup.parseBodyFragment(html), let body = doc.body() else { return nil }
            let builder = Builder(inlineImage: inlineImage)
            builder.walkChildren(of: body, inline: InlineState())
            builder.flushParagraph()   // trailing text with no closing block
            return builder.output
        }
        guard let out else { return nil }
        // Normalize: the editor's model never ends with a dangling newline.
        if out.string.hasSuffix("\n") { out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1)) }
        return out.length > 0 ? out : nil
        #else
        return nil
        #endif
    }

    #if canImport(SwiftSoup)

    /// Inline formatting inherited from ancestor tags while walking.
    private struct InlineState {
        var bold = false, italic = false, underline = false, strike = false, code = false
        var link: String?
    }

    private final class Builder {
        let output = NSMutableAttributedString()
        let inlineImage: InlineImageResolver
        /// The paragraph being accumulated (inline runs), flushed on block edges.
        private var paragraph = NSMutableAttributedString()
        private var paragraphHasContent = false

        init(inlineImage: @escaping InlineImageResolver) { self.inlineImage = inlineImage }

        // MARK: Walking

        func walkChildren(of element: Element, inline: InlineState,
                          block: BlockStyle = .body, listLevel: Int = 0, listNumber: inout Int) {
            for node in element.getChildNodes() {
                walk(node, inline: inline, block: block, listLevel: listLevel, listNumber: &listNumber)
            }
        }

        func walkChildren(of element: Element, inline: InlineState,
                          block: BlockStyle = .body, listLevel: Int = 0) {
            var n = 1
            walkChildren(of: element, inline: inline, block: block, listLevel: listLevel, listNumber: &n)
        }

        private func walk(_ node: Node, inline: InlineState, block: BlockStyle,
                          listLevel: Int, listNumber: inout Int) {
            if let text = node as? TextNode {
                append(text.text(), inline: inline, block: block)
                return
            }
            guard let el = node as? Element else { return }
            var inline = inline
            switch el.tagName() {
            case "strong", "b": inline.bold = true
            case "em", "i":     inline.italic = true
            case "u":           inline.underline = true
            case "s", "del", "strike": inline.strike = true
            case "code":
                // <code> directly inside <pre> is the code BLOCK's text, not inline code.
                if block != .codeBlock { inline.code = true }
            case "a":
                inline.link = (try? el.attr("href")).flatMap { $0.isEmpty ? nil : $0 }
            case "br":
                append("\u{2028}", inline: inline, block: block, literal: true)
                return
            case "img":
                let src = (try? el.attr("src")) ?? ""
                if src.hasPrefix("cid:"), let image = inlineImage(String(src.dropFirst(4))) {
                    // Honor the authored width when the HTML carries one, so a
                    // resized image reopens at the size it was left at.
                    let authored = (try? el.attr("width")).flatMap { Int($0) }.map { max($0, 1) }
                    let payload = authored.map(image.withDisplayWidth) ?? image
                    paragraph.append(InlineImageAdoption.run(for: payload))
                    paragraphHasContent = true
                }
                return
            case "h1", "h2":
                flushParagraph()
                walkChildren(of: el, inline: inline, block: el.tagName() == "h1" ? .heading1 : .heading2)
                flushParagraph(as: el.tagName() == "h1" ? .heading1 : .heading2)
                return
            case "small":
                // Our own output nests <small> inside a <div>; foreign HTML
                // may not. Either way its content lands as a fine-print block.
                flushParagraph()
                walkChildren(of: el, inline: inline, block: .small)
                flushParagraph(as: .small)
                return
            case "blockquote":
                flushParagraph()
                // The serializer wraps each quote line in a <div>; foreign HTML may
                // put text straight inside. Both land as quote paragraphs.
                walkChildren(of: el, inline: inline, block: .quote)
                flushParagraph(as: .quote)
                return
            case "pre":
                flushParagraph()
                // One code block = ONE paragraph, its lines joined with U+2028
                // (the editor's representation; see BlockStyle.codeBlockOuterMargin).
                let text = (try? el.text(trimAndNormaliseWhitespace: false)) ?? el.ownText()
                let joined = text
                    .trimmingCharacters(in: .newlines)
                    .replacingOccurrences(of: "\n", with: "\u{2028}")
                if !joined.isEmpty {
                    append(joined, inline: InlineState(), block: .codeBlock, literal: true)
                    flushParagraph(as: .codeBlock)
                }
                return
            case "ul", "ol":
                flushParagraph()
                walkList(el, inline: inline, level: listLevel)
                return
            case "div", "p":
                flushParagraph(as: block == .body ? .body : block)
                walkChildren(of: el, inline: inline, block: block, listLevel: listLevel, listNumber: &listNumber)
                flushParagraph(as: block == .body ? .body : block)
                return
            default:
                break   // unknown tag: contribute children/text as-is
            }
            walkChildren(of: el, inline: inline, block: block, listLevel: listLevel, listNumber: &listNumber)
        }

        /// Lists: each <li>'s own inline content becomes one marker-prefixed
        /// paragraph; a nested <ul>/<ol> inside the <li> recurses a level deeper.
        private func walkList(_ list: Element, inline: InlineState, level: Int) {
            let isNumbered = list.tagName() == "ol"
            var number = 1
            for li in list.children() where li.tagName() == "li" {
                flushParagraph()
                var nested: [Element] = []
                for child in li.getChildNodes() {
                    if let el = child as? Element, el.tagName() == "ul" || el.tagName() == "ol" {
                        nested.append(el)   // emit after this item's own line
                        continue
                    }
                    var n = 1
                    walk(child, inline: inline,
                         block: isNumbered ? .numberedList : .bulletList,
                         listLevel: level, listNumber: &n)
                }
                flushListItem(isNumbered: isNumbered, number: number, level: level)
                if !nested.isEmpty {
                    for el in nested { walkList(el, inline: inline, level: min(level + 1, ListMarker.maxLevel)) }
                }
                number += 1
            }
        }

        // MARK: Emission

        private func append(_ text: String, inline: InlineState, block: BlockStyle, literal: Bool = false) {
            // Whitespace-only HTML text nodes between blocks are formatting noise.
            let cleaned = literal ? text : text.replacingOccurrences(of: "\n", with: " ")
            if !literal, cleaned.trimmingCharacters(in: .whitespaces).isEmpty, !paragraphHasContent { return }
            var attrs: [NSAttributedString.Key: Any] = [
                .foregroundColor: block.textColor,
            ]
            var font = block.baseFont
            if inline.code || block == .codeBlock { font = EditorFont.mono }
            if inline.bold || inline.italic {
                var traits: NSFontTraitMask = []
                if inline.bold { traits.insert(.boldFontMask) }
                if inline.italic { traits.insert(.italicFontMask) }
                font = NSFontManager.shared.convert(font, toHaveTrait: traits)
            }
            attrs[.font] = font
            if inline.code { attrs[.pmCode] = true; attrs[.backgroundColor] = EditorColor.codeBackground }
            if inline.underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if inline.strike { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = inline.link { attrs[.link] = link }
            paragraph.append(NSAttributedString(string: cleaned, attributes: attrs))
            if !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { paragraphHasContent = true }
        }

        /// Close the current paragraph as `block` (body by default). The
        /// serializer's empty line (`<div><br></div>`) arrives here as a
        /// paragraph holding only the U+2028 soft-break placeholder — it
        /// flushes as a genuinely empty line, not a stray line separator.
        func flushParagraph(as block: BlockStyle = .body) {
            guard paragraph.length > 0 else { return }
            defer { paragraph = NSMutableAttributedString(); paragraphHasContent = false }
            // A paragraph that is ONLY the soft-break placeholder is an empty line.
            let content: NSAttributedString
            if paragraph.string == "\u{2028}" {
                content = NSAttributedString()
            } else {
                content = paragraph
            }
            let para = NSMutableAttributedString(attributedString: content)
            para.append(NSAttributedString(string: "\n"))
            let full = NSRange(location: 0, length: para.length)
            para.addAttribute(.pmBlock, value: block.rawValue, range: full)
            para.addAttribute(.paragraphStyle, value: block.paragraphStyle(), range: full)
            // Runs without a font (the bare newline / empty line) get the block's base.
            para.enumerateAttribute(.font, in: full) { value, range, _ in
                if value == nil { para.addAttribute(.font, value: block.baseFont, range: range) }
            }
            para.enumerateAttribute(.foregroundColor, in: full) { value, range, _ in
                if value == nil { para.addAttribute(.foregroundColor, value: block.textColor, range: range) }
            }
            output.append(para)
        }

        private func flushListItem(isNumbered: Bool, number: Int, level: Int) {
            let block: BlockStyle = isNumbered ? .numberedList : .bulletList
            let marker = ListMarker.prefix(isNumbered: isNumbered, number: number, level: level)
            let para = NSMutableAttributedString(
                string: marker,
                attributes: [.font: block.baseFont, .foregroundColor: block.textColor])
            para.append(paragraph)
            para.append(NSAttributedString(string: "\n"))
            let full = NSRange(location: 0, length: para.length)
            para.addAttribute(.pmBlock, value: block.rawValue, range: full)
            para.addAttribute(.pmListLevel, value: level, range: full)
            para.addAttribute(.paragraphStyle, value: block.paragraphStyle(level: level), range: full)
            para.enumerateAttribute(.font, in: full) { value, range, _ in
                if value == nil { para.addAttribute(.font, value: block.baseFont, range: range) }
            }
            para.enumerateAttribute(.foregroundColor, in: full) { value, range, _ in
                if value == nil { para.addAttribute(.foregroundColor, value: block.textColor, range: range) }
            }
            output.append(para)
            paragraph = NSMutableAttributedString()
            paragraphHasContent = false
        }
    }
    #endif
}

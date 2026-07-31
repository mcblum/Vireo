import AppKit

/// Serializes the editor's NSAttributedString to **clean, minimal, semantic
/// HTML** (and a plaintext alternative). Deliberately not
/// `NSAttributedString.data(.html)` — that emits bloated span/inline-style soup.
/// Minimal semantic markup renders reliably across every recipient's client.
enum RichTextSerializer {

    /// Brand violet (the light-mode `--accent`) used to color outbound links.
    private static let brandLinkColor = "#7c4585"

    /// Collects inline images discovered while serializing.
    final class InlineCollector {
        var images: [PMInlineImage] = []
        /// Ship images with their metadata intact (the draft's "Keep Metadata"
        /// choice) instead of the default strip.
        var preservesMetadata = false
    }

    static func html(from attr: NSAttributedString) -> String { htmlWithInline(from: attr).html }

    /// HTML plus any inline images (as `cid:` references) embedded in the body.
    static func htmlWithInline(from attr: NSAttributedString,
                               preservingImageMetadata: Bool = false) -> (html: String, inline: [PMInlineImage]) {
        let collector = InlineCollector()
        collector.preservesMetadata = preservingImageMetadata
        let html = render(attr, collector: collector)
        return (html, collector.images)
    }

    private static func render(_ attr: NSAttributedString, collector: InlineCollector) -> String {
        let ns = attr.string as NSString

        // Collect (block, level, inner-attributed) per paragraph, stripping the
        // list marker so it doesn't end up in the <li> text.
        var items: [(block: BlockStyle, level: Int, sub: NSAttributedString)] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length),
                               options: .byParagraphs) { _, paraRange, _, _ in
            let block = paraRange.length > 0
                ? (attr.attribute(.pmBlock, at: paraRange.location, effectiveRange: nil) as? String)
                    .flatMap(BlockStyle.init) ?? .body
                : .body
            var range = paraRange
            var level = 0
            let paraStr = ns.substring(with: paraRange)
            if block == .bulletList || block == .numberedList {
                level = ListRenumberer.level(of: attr, at: paraRange.location)
                if let m = ListMarker.parse(paraStr) {
                    range = NSRange(location: paraRange.location + m.length,
                                    length: paraRange.length - m.length)
                }
            }
            items.append((block, level, attr.attributedSubstring(from: range)))
        }

        var out = ""
        // Open lists, outermost first. Each entry has an open <li> awaiting either
        // a sibling (</li><li>), a nested list (which lives INSIDE it), or close.
        var stack: [String] = []
        var inPre = false       // a <pre><code> code block currently open
        var inQuote = false     // a <blockquote> currently open
        func closeTopList()  { if let t = stack.popLast() { out += "</li></\(t)>" } }
        func closeAllLists() { while !stack.isEmpty { closeTopList() } }
        func closePre()      { if inPre { out += "</code></pre>"; inPre = false } }
        func closeQuote()    { if inQuote { out += "</blockquote>"; inQuote = false } }
        for item in items {
            // A code block is literal text: emit escaped plain text (no inline tags),
            // joining consecutive code lines inside a single <pre><code>.
            if item.block == .codeBlock {
                closeAllLists()
                closeQuote()
                if inPre { out += "\n" } else { out += "<pre><code>"; inPre = true }
                // Code-block lines are joined with U+2028 inside one paragraph; emit
                // each as a real newline within the <pre>.
                out += escape(item.sub.string.replacingOccurrences(of: "\u{2028}", with: "\n"))
                continue
            }
            closePre()
            if item.block != .quote { closeQuote() }
            let inner = inlineHTML(item.sub, into: collector)
            switch item.block {
            case .bulletList, .numberedList:
                let tag = item.block == .bulletList ? "ul" : "ol"
                // A sub-list nests inside its parent's still-open <li>; clamp the
                // level to one past the current depth so skipped levels can't
                // produce lists dangling outside any parent.
                let level = min(item.level, stack.count)
                while stack.count > level + 1 { closeTopList() }
                if stack.count == level + 1 {
                    if stack.last == tag { out += "</li><li>\(inner)" }
                    else { closeTopList(); out += "<\(tag)><li>\(inner)"; stack.append(tag) }
                } else {
                    out += "<\(tag)><li>\(inner)"; stack.append(tag)
                }
            case .heading1: closeAllLists(); out += "<h1>\(inner)</h1>"
            case .heading2: closeAllLists(); out += "<h2>\(inner)</h2>"
            case .quote:
                // Consecutive quote paragraphs share ONE blockquote (per-paragraph
                // blockquotes render as a stack of gappy indent bars, and quote
                // strippers treat each as a separate quote).
                closeAllLists()
                if !inQuote { out += "<blockquote>"; inQuote = true }
                out += inner.isEmpty ? "<div><br></div>" : "<div>\(inner)</div>"
            // <div> (not <p>) so lines are single-spaced; <p>'s 1em margins
            // balloon spacing in most mail clients.
            case .body:     closeAllLists(); out += inner.isEmpty ? "<div><br></div>" : "<div>\(inner)</div>"
            // <small> is the HTML element FOR fine print — semantic, and
            // universally rendered by mail clients.
            case .small:    closeAllLists(); out += inner.isEmpty ? "<div><br></div>" : "<div><small>\(inner)</small></div>"
            case .codeBlock: break   // handled above
            }
        }
        closeAllLists()
        closePre()
        closeQuote()
        return out
    }

    static func plain(from attr: NSAttributedString) -> String {
        // Indent nested list items and swap the marker's tab for a space, so the
        // text/plain alternative reads as an outline too. The in-block line
        // separator (U+2028) becomes a real newline everywhere.
        let ns = attr.string as NSString
        var lines: [String] = []
        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length),
                               options: [.byParagraphs, .substringNotRequired]) { _, paraRange, _, _ in
            var line = ns.substring(with: paraRange)
            if paraRange.length > 0,
               let raw = attr.attribute(.pmBlock, at: paraRange.location, effectiveRange: nil) as? String,
               let block = BlockStyle(rawValue: raw),
               block == .bulletList || block == .numberedList,
               let m = ListMarker.parse(line) {
                let level = ListRenumberer.level(of: attr, at: paraRange.location)
                let marker = String(line.prefix(m.length)).replacingOccurrences(of: "\t", with: " ")
                line = String(repeating: "  ", count: level) + marker + String(line.dropFirst(m.length))
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n").replacingOccurrences(of: "\u{2028}", with: "\n")
    }

    // MARK: - Inline runs → semantic tags

    private static func inlineHTML(_ s: NSAttributedString, into collector: InlineCollector) -> String {
        var out = ""
        let full = NSRange(location: 0, length: s.length)
        s.enumerateAttributes(in: full) { attrs, range, _ in
            // Inline image run → cid reference + collect the bytes. The bytes are
            // scaled to the size the user actually left the image at, so a 4MB
            // screenshot dragged small ships as a small part.
            //
            // Guarded on the run actually containing the attachment character:
            // .pmInlineImage historically leaked into typingAttributes (AppKit
            // strips .attachment but not custom keys), so ordinary text typed
            // after an image carried the payload and serialized as a SECOND
            // <img> — every sent inline image arrived doubled. The leak is
            // fixed at the source (refresh() strips it), but drafts saved by
            // older builds still carry polluted runs; those render here as the
            // text they are. Parts dedupe by cid — two genuine copies of one
            // image ship one part.
            let rawText = (s.string as NSString).substring(with: range)
            if let img = attrs[.pmInlineImage] as? PMInlineImage, rawText.contains("\u{FFFC}") {
                let sent = InlineImageSizing.scaledForSend(
                    img, preserveMetadata: collector.preservesMetadata)
                if !collector.images.contains(where: { $0.cid == sent.cid }) {
                    collector.images.append(sent)
                }
                let tag = "<img src=\"cid:\(sent.cid)\" width=\"\(sent.displayWidth)\" style=\"max-width:100%; height:auto;\">"
                out += escape(rawText)
                    .replacingOccurrences(of: "\u{2028}", with: "<br>")
                    .replacingOccurrences(of: "\u{FFFC}", with: tag)
                return
            }
            // U+2028 soft line breaks (Shift+Return) → <br> within the paragraph.
            // U+FFFC with no payload is an attachment we couldn't adopt (not an
            // image) — drop it rather than shipping an invisible junk character.
            var text = escape(rawText)
                .replacingOccurrences(of: "\u{2028}", with: "<br>")
                .replacingOccurrences(of: "\u{FFFC}", with: "")
            if text.isEmpty { return }
            if (attrs[.pmCode] as? Bool) ?? false { text = "<code>\(text)</code>" }
            if let font = attrs[.font] as? NSFont {
                let traits = NSFontManager.shared.traits(of: font)
                if traits.contains(.italicFontMask) { text = "<em>\(text)</em>" }
                if traits.contains(.boldFontMask)   { text = "<strong>\(text)</strong>" }
            }
            if (attrs[.underlineStyle] as? Int ?? 0) != 0 { text = "<u>\(text)</u>" }
            if (attrs[.strikethroughStyle] as? Int ?? 0) != 0 { text = "<s>\(text)</s>" }
            if let link = attrs[.link] {
                let href = (link as? URL)?.absoluteString ?? (link as? String) ?? "#"
                // Brand violet for outbound links (email is light-background by
                // default; the editor uses the adaptive Theme.accentNSColor).
                text = "<a href=\"\(escapeAttr(href))\" style=\"color:\(brandLinkColor)\">\(text)</a>"
            }
            out += text
        }
        return out
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }
    private static func escapeAttr(_ s: String) -> String {
        escape(s).replacingOccurrences(of: "\"", with: "&quot;")
    }
}

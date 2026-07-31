import AppKit

/// The entire allowed format vocabulary. If it's not here, you can't do it —
/// that's the constraint that keeps compose sleek AND keeps outbound HTML
/// minimal enough to render reliably in every recipient's client.
enum InlineStyle: String, CaseIterable {
    case bold, italic, underline, strikethrough, code, link
}

enum BlockStyle: String, CaseIterable {
    case body, heading1, heading2, quote, bulletList, numberedList, codeBlock
    /// Fine print (0.0.55, owner ruling): a SEMANTIC size step below body —
    /// disclaimers, legal boilerplate, trailing notes. Serializes to <small>
    /// (the HTML element specified for exactly this), completing the scale
    /// H1 > H2 > Body > Small without opening font-size soup.
    case small
}

/// Detects a leading "<digits>.\t" numbered-list marker on a paragraph string —
/// numbered items carry a literal marker like bullets do (NSTextList is unreliable).
enum NumberedMarker {
    /// (length in characters, the item number) if `s` starts with "N.\t", else nil.
    static func parse(_ s: String) -> (length: Int, number: Int)? {
        let digits = s.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return nil }
        let rest = s.dropFirst(digits.count)
        guard rest.first == ".", rest.dropFirst().first == "\t" else { return nil }
        return (digits.count + 2, Int(digits) ?? 1)   // digits + "." + "\t" (all single UTF-16 units)
    }
}

/// The literal in-text list markers ("•\t", "◦\t", "3.\t") — parsing and
/// generation for both list kinds at every indent level. Lists keep literal
/// markers (predictable, serializes cleanly) plus a `.pmListLevel` paragraph
/// attribute for nesting; `ListRenumberer` keeps the numbers/glyphs honest.
enum ListMarker {
    /// Deepest allowed sub-list. Notion-ish; email deeper than this is noise.
    static let maxLevel = 3

    /// Bullet glyph per level (•, ◦, ▪ — Notion's cycle), clamped at the deepest.
    /// All are single UTF-16 units, so marker length stays 2 ("glyph\t").
    static let bulletGlyphs = ["•", "◦", "▪", "▪"]

    static func bulletPrefix(level: Int) -> String {
        "\(bulletGlyphs[max(0, min(level, bulletGlyphs.count - 1))])\t"
    }

    static func numberPrefix(_ n: Int) -> String { "\(n).\t" }

    /// Parse any list marker at the start of a paragraph string.
    /// Returns the marker's UTF-16 length and, for numbered items, its number.
    static func parse(_ s: String) -> (length: Int, isNumbered: Bool, number: Int)? {
        if let m = NumberedMarker.parse(s) { return (m.length, true, m.number) }
        for glyph in bulletGlyphs where s.hasPrefix("\(glyph)\t") {
            return (2, false, 0)
        }
        return nil
    }

    /// The marker a list item should carry: its glyph for bullets, `number` for
    /// numbered items.
    static func prefix(isNumbered: Bool, number: Int, level: Int) -> String {
        isNumbered ? numberPrefix(number) : bulletPrefix(level: level)
    }
}

extension NSAttributedString.Key {
    /// Per-paragraph block kind (BlockStyle.rawValue). Drives serialization.
    static let pmBlock = NSAttributedString.Key("pmBlock")
    /// List-item indent level (Int, 0 = top). Only on bullet/numbered paragraphs;
    /// drives the marker glyph, the paragraph indent, and nested serialization.
    static let pmListLevel = NSAttributedString.Key("pmListLevel")
    /// Inline-code marker (so we can map runs → <code> regardless of font).
    static let pmCode = NSAttributedString.Key("pmCode")
    /// Inline image payload (PMInlineImage) on an attachment run — carries the
    /// bytes + MIME so the serializer can emit a `cid:` reference and the mailer
    /// can attach the related part.
    static let pmInlineImage = NSAttributedString.Key("pmInlineImage")
    /// Live auto-variable payload (PMAutoVar) on a resolved {{to.first}}-class
    /// run (0.0.55): the run's TEXT is the current value; the payload remembers
    /// which variable and what was written, so recipient changes re-resolve
    /// untouched runs and user-edited runs demote to plain prose.
    static let pmAutoVar = NSAttributedString.Key("pmAutoVar")
}

/// A resolved auto variable that stays LIVE in the body (Matt's ruling
/// 2026-07-30): displays its current value, re-resolves while its text still
/// equals `expected`, becomes ordinary prose the moment the user edits it.
/// NSSecureCoding so it survives the DraftStore keyed archive (the 0.0.54
/// crash-loop lesson: every codable-reachable NSCoding type must round-trip).
final class PMAutoVar: NSObject, NSSecureCoding {
    static let supportsSecureCoding = true

    /// The variable's canonical name ("to.first").
    let name: String
    /// The value this run was last resolved to — if the run's text no longer
    /// matches, the user edited it and their words win.
    let expected: String

    init(name: String, expected: String) {
        self.name = name
        self.expected = expected
    }

    func encode(with coder: NSCoder) {
        coder.encode(name as NSString, forKey: "name")
        coder.encode(expected as NSString, forKey: "expected")
    }

    convenience init?(coder: NSCoder) {
        guard let name = coder.decodeObject(of: NSString.self, forKey: "name") as String?,
              let expected = coder.decodeObject(of: NSString.self, forKey: "expected") as String?
        else { return nil }
        self.init(name: name, expected: expected)
    }
}

/// An image embedded in the message body. `cid` links the `<img src="cid:…">` in
/// the HTML to the related MIME part. NSSecureCoding so it survives the keyed
/// archive DraftStore uses (RTF can't carry custom attributes — see DraftStore).
final class PMInlineImage: NSObject, NSSecureCoding {
    static let supportsSecureCoding = true

    let cid: String
    let mimeType: String
    let data: Data
    /// Intended on-screen width in points. Emitted as the `<img width>` so mail
    /// clients render at the real size instead of stretching to the container.
    let displayWidth: Int

    init(cid: String, mimeType: String, data: Data, displayWidth: Int) {
        self.cid = cid; self.mimeType = mimeType; self.data = data
        self.displayWidth = displayWidth
    }

    /// A copy at a new display width. Resizing never touches the bytes — the
    /// original stays in the draft so scaling back up is lossless; the send
    /// path re-encodes a scaled copy at serialization time.
    func withDisplayWidth(_ width: Int) -> PMInlineImage {
        PMInlineImage(cid: cid, mimeType: mimeType, data: data, displayWidth: width)
    }

    func encode(with coder: NSCoder) {
        coder.encode(cid as NSString, forKey: "cid")
        coder.encode(mimeType as NSString, forKey: "mimeType")
        coder.encode(data as NSData, forKey: "data")
        coder.encode(displayWidth, forKey: "displayWidth")
    }

    convenience init?(coder: NSCoder) {
        guard let cid = coder.decodeObject(of: NSString.self, forKey: "cid") as String?,
              let mime = coder.decodeObject(of: NSString.self, forKey: "mimeType") as String?,
              let data = coder.decodeObject(of: NSData.self, forKey: "data") as Data? else { return nil }
        self.init(cid: cid, mimeType: mime, data: data,
                  displayWidth: coder.decodeInteger(forKey: "displayWidth"))
    }
}

/// Typography for the editor. One small, deliberate scale.
enum EditorFont {
    static let body = NSFont.systemFont(ofSize: 15)
    static let small = NSFont.systemFont(ofSize: 12)   // fine print (BlockStyle.small)
    static let h1   = NSFont.systemFont(ofSize: 26, weight: .bold)
    static let h2   = NSFont.systemFont(ofSize: 20, weight: .semibold)
    static let mono = NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
}

/// Editor-only colors. Inline code gets a faint chip behind it so it reads as
/// code even against the dark compose background — lighter in dark mode, darker
/// in light mode, both subtle.
enum EditorColor {
    static let codeBackground = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.12)
            : NSColor(white: 0.0, alpha: 0.06)
    }
    /// The full-width chip drawn behind a multi-line code block.
    static let codeBlockBackground = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.07)
            : NSColor(white: 0.0, alpha: 0.045)
    }
    /// The vertical accent bar drawn to the left of a block quote.
    static let quoteBar = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1.0, alpha: 0.30)
            : NSColor(white: 0.0, alpha: 0.24)
    }
}

extension BlockStyle {
    /// Base font for the block (inline bold/italic are layered on top).
    var baseFont: NSFont {
        switch self {
        case .heading1: return EditorFont.h1
        case .heading2: return EditorFont.h2
        case .codeBlock: return EditorFont.mono
        case .small: return EditorFont.small
        case .body, .quote, .bulletList, .numberedList: return EditorFont.body
        }
    }

    /// Horizontal text padding inside a code block (the drawn background extends a
    /// little beyond this; see EditorLayoutManager).
    static let codeBlockTextInset: CGFloat = 14
    /// Vertical gap reserved above/below the code block, so surrounding text clears
    /// the drawn chip. A code block is a single paragraph (its lines separated by
    /// U+2028), so this paragraph spacing lands only at the block's outer edges —
    /// inter-line spacing is `lineSpacing`.
    static let codeBlockOuterMargin: CGFloat = 12

    /// Horizontal shift per list indent level (Tab sub-lists).
    static let listLevelIndent: CGFloat = 24

    func paragraphStyle(level: Int = 0) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        // Comfortable line-height for reading. Body adds no paragraph spacing, so a
        // single Return drops to the next line (a true line break) and a second
        // Return leaves one clean blank line of paragraph separation — the familiar
        // plain-text-email rhythm.
        p.lineSpacing = 4
        p.paragraphSpacing = 8
        let indent = CGFloat(max(0, min(level, ListMarker.maxLevel))) * Self.listLevelIndent
        switch self {
        case .body, .small: p.paragraphSpacing = 0   // fine print keeps body rhythm
        case .heading1, .heading2: p.paragraphSpacingBefore = 6
        case .quote: p.headIndent = 22; p.firstLineHeadIndent = 22
        case .codeBlock:
            p.lineSpacing = 4
            p.paragraphSpacing = Self.codeBlockOuterMargin
            p.paragraphSpacingBefore = Self.codeBlockOuterMargin
            p.firstLineHeadIndent = Self.codeBlockTextInset
            p.headIndent = Self.codeBlockTextInset
            p.tailIndent = -Self.codeBlockTextInset
        case .bulletList:
            // "•\t<text>" — marker at the level's indent, tab to the text column;
            // wrapped lines align under the text.
            p.paragraphSpacing = 3   // keep list items tight
            p.firstLineHeadIndent = indent
            p.headIndent = indent + 18
            p.tabStops = [NSTextTab(textAlignment: .left, location: indent + 18)]
            p.defaultTabInterval = 18
        case .numberedList:
            // "N.\t<text>" — a touch wider than bullets to fit two-digit numbers.
            p.paragraphSpacing = 3
            p.firstLineHeadIndent = indent
            p.headIndent = indent + 26
            p.tabStops = [NSTextTab(textAlignment: .left, location: indent + 26)]
            p.defaultTabInterval = 26
        }
        return p
    }

    var textColor: NSColor { self == .quote ? .secondaryLabelColor : .labelColor }
}

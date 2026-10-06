import AppKit

/// Markdown shortcuts run from `handleTextChange`: inline (`**bold**`,
/// `*italic*`, `~~strike~~`, `` `code` ``) and block-start prefixes.
/// Split out of RichTextController.swift (#9).
extension RichTextController {

    /// Inline markdown: when a closing delimiter is typed, wrap the run and
    /// drop the delimiters. Inner content can't contain the delimiter char,
    /// which avoids firing mid-typing (e.g. while building "**bold**").
    func applyInlineShortcut() {
        guard !isMutating, let tv = textView, let ts = tv.textStorage else { return }
        let sel = tv.selectedRange()
        guard sel.length == 0, sel.location > 0 else { return }
        let ns = tv.string as NSString
        let para = ns.paragraphRange(for: NSRange(location: sel.location - 1, length: 0))
        let prefixLen = sel.location - para.location
        guard prefixLen > 1 else { return }
        let line = ns.substring(with: NSRange(location: para.location, length: prefixLen))

        let rules: [(String, InlineStyle)] = [
            ("\\*\\*([^*]+)\\*\\*$", .bold),
            ("~~([^~]+)~~$", .strikethrough),
            ("(?<!\\*)\\*([^*]+)\\*$", .italic),
            ("`([^`]+)`$", .code),
        ]
        for (pattern, style) in rules {
            guard let re = try? NSRegularExpression(pattern: pattern) else { continue }
            let lineNS = line as NSString
            guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: lineNS.length)),
                  m.range(at: 1).location != NSNotFound else { continue }
            let inner = lineNS.substring(with: m.range(at: 1))
            let startAbs = para.location + m.range.location
            withEdit(ts, tv) {
                ts.replaceCharacters(in: NSRange(location: startAbs, length: m.range.length), with: inner)
                applyStyle(style, on: true, range: NSRange(location: startAbs, length: (inner as NSString).length), ts: ts)
            }
            tv.setSelectedRange(NSRange(location: startAbs + (inner as NSString).length, length: 0))
            clearTypingStyles(tv)   // so following text isn't styled
            return
        }
    }

    private func applyStyle(_ style: InlineStyle, on: Bool, range: NSRange, ts: NSTextStorage) {
        switch style {
        case .bold:          setTrait(.boldFontMask, on: on, range: range, ts: ts)
        case .italic:        setTrait(.italicFontMask, on: on, range: range, ts: ts)
        case .underline:     setLine(.underlineStyle, on: on, range: range, ts: ts)
        case .strikethrough: setLine(.strikethroughStyle, on: on, range: range, ts: ts)
        case .code:          setCode(on: on, range: range, ts: ts)
        case .link:          break
        }
    }

    private func clearTypingStyles(_ tv: NSTextView) {
        var attrs = tv.typingAttributes
        let fm = NSFontManager.shared
        if (attrs[.pmCode] as? Bool) == true {
            attrs[.font] = EditorFont.body
        } else if let f = attrs[.font] as? NSFont {
            attrs[.font] = fm.convert(fm.convert(f, toNotHaveTrait: .boldFontMask), toNotHaveTrait: .italicFontMask)
        }
        attrs[.underlineStyle] = nil
        attrs[.strikethroughStyle] = nil
        attrs[.pmCode] = nil
        attrs[.backgroundColor] = nil
        tv.typingAttributes = attrs
    }

    func applyBlockShortcut() {
        guard !isMutating, let tv = textView, let ts = tv.textStorage, ts.length > 0 else { return }
        let sel = tv.selectedRange()
        let nsText = tv.string as NSString
        let para = nsText.paragraphRange(for: NSRange(location: max(0, sel.location - 1), length: 0))
        let line = nsText.substring(with: para)
        for (prefix, block) in MarkdownShortcut.blockPrefixes where line.hasPrefix(prefix) {
            withEdit(ts, tv) {
                ts.replaceCharacters(in: NSRange(location: para.location, length: prefix.count), with: "")
            }
            tv.setSelectedRange(NSRange(location: para.location, length: 0))
            setBlock(block)
            break
        }
    }
}

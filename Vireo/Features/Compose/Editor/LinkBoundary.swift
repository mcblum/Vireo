import AppKit

/// Where a link STOPS when you keep typing after it.
///
/// AppKit rebuilds `typingAttributes` from the character before the caret, so
/// everything typed after a linked run inherits that run's attributes — the same
/// class of bug `RichTextController.refresh()` already defuses for
/// `.pmInlineImage` and `.pmAutoVar`. For links it is worse than cosmetic: the
/// text looks linked AND serializes inside the `<a>`, so "see example.com now"
/// went out with " now" inside the anchor (owner report, 2026-09-18).
///
/// The rule is the one people already expect from every other editor: the space
/// ends the link. A link can't contain whitespace at its trailing edge, so the
/// moment whitespace lands at the END of a linked run, that whitespace and
/// everything after it are ordinary text again.
///
/// Deliberately does NOT fire mid-link — typing a space inside "click here"
/// keeps one `<a>` rather than splitting it in two. Only whitespace with no
/// linked character after it closes anything.
enum LinkBoundary {
    /// The attributes `RichTextController.applyLink` puts on a linked run. All
    /// three come off together — dropping `.link` alone would leave accent-
    /// coloured underlined text that isn't a link, which reads as a bug.
    static let linkAttributes: [NSAttributedString.Key] = [.link, .foregroundColor, .underlineStyle]

    /// Whitespace that ends a link. U+2028 is the editor's soft line break
    /// (⇧Return, serialized `<br>`); U+2029 is a paragraph separator.
    static func isClosingWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r"
            || scalar == "\u{2028}" || scalar == "\u{2029}"
    }

    /// The range of just-typed whitespace that should end a link, or nil when
    /// there is nothing to close.
    ///
    /// `caret` is the insertion point AFTER the edit, so `caret - 1` is the
    /// character that was just typed. Returns non-nil only when that character
    /// is whitespace, carries a link, and no character carrying the SAME link
    /// follows it — i.e. the caret sits at the trailing edge of the link.
    static func runToClose(in attr: NSAttributedString, caret: Int) -> NSRange? {
        guard caret > 0, caret <= attr.length else { return nil }
        let typed = caret - 1
        let ns = attr.string as NSString
        guard let scalar = Unicode.Scalar(ns.character(at: typed)),
              isClosingWhitespace(scalar) else { return nil }
        guard let link = attr.attribute(.link, at: typed, effectiveRange: nil) else { return nil }
        // Something linked after the caret means we're inside a link, not at its end.
        if caret < attr.length,
           let next = attr.attribute(.link, at: caret, effectiveRange: nil),
           sameLink(link, next) {
            return nil
        }
        return NSRange(location: typed, length: 1)
    }

    /// `.link` values arrive as either URL or String depending on how the run was
    /// built (ours are URLs; a rich paste can bring Strings), so compare as text.
    private static func sameLink(_ a: Any, _ b: Any) -> Bool {
        func text(_ v: Any) -> String? {
            if let url = v as? URL { return url.absoluteString }
            return v as? String
        }
        guard let x = text(a), let y = text(b) else { return false }
        return x == y
    }
}

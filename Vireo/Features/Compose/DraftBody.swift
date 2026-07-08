import AppKit

/// Assembles the initial body of a draft: the caret paragraph(s), the sending
/// account's signature (a rich body from the signature library — Settings ▸
/// Signatures), and — for reply/forward — the quoted history below it (the
/// signature sits ABOVE the quote, Apple Mail convention). Insertion happens
/// ONCE, at draft creation, from the initially resolved FROM account; switching
/// the From account in the composer does not swap the signature. Pure
/// input→output so tests can pin the ordering and the no-op cases.
enum DraftBody {

    /// The editor's body-paragraph attributes for prefilled draft text. A bare
    /// NSAttributedString renders default-BLACK ink, unreadable in dark mode —
    /// labelColor is the dynamic ink the reply/quote prefills use too. The
    /// caret/blank-line paragraphs carry these; the signature body keeps its
    /// OWN attributes verbatim (it was written in the same editor — flattening
    /// it here would strip its formatting).
    static var bodyAttributes: [NSAttributedString.Key: Any] {
        [
            .font: EditorFont.body,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: BlockStyle.body.paragraphStyle(),
            .pmBlock: BlockStyle.body.rawValue,
        ]
    }

    /// The signature to insert, or nil when there is nothing to insert (no
    /// signature resolved, or a visually-empty body — whitespace/newlines only
    /// must not leave stray blank lines in every draft). Leading/trailing
    /// whitespace is trimmed with the inner attributes intact.
    static func trimmedSignature(_ signature: NSAttributedString?) -> NSAttributedString? {
        guard let signature else { return nil }
        let ns = signature.string as NSString
        let whitespace = CharacterSet.whitespacesAndNewlines
        var start = 0
        var end = ns.length
        while start < end,
              let scalar = Unicode.Scalar(ns.character(at: start)), whitespace.contains(scalar) {
            start += 1
        }
        while end > start,
              let scalar = Unicode.Scalar(ns.character(at: end - 1)), whitespace.contains(scalar) {
            end -= 1
        }
        guard end > start else { return nil }   // visually empty
        return signature.attributedSubstring(from: NSRange(location: start, length: end - start))
    }

    /// A NEW message body (⌘N / mailto / MCP compose): any prefilled text, then
    /// an empty paragraph (the caret starts at the top) with the signature
    /// below it. No signature → just the prefill (an empty body stays empty).
    static func newMessage(signature: NSAttributedString?, prefill: String = "") -> NSAttributedString {
        guard let sig = trimmedSignature(signature) else {
            return NSAttributedString(string: prefill, attributes: bodyAttributes)
        }
        let result = NSMutableAttributedString(string: prefill + "\n\n", attributes: bodyAttributes)
        result.append(sig)
        return result
    }

    /// A REPLY/FORWARD body: two blank lines for the new text (the caret starts
    /// at the top), the signature, then the quoted history below it. No
    /// signature → the caret paragraphs + quote, exactly as before.
    static func replyOrForward(signature: NSAttributedString?, quote: NSAttributedString) -> NSAttributedString {
        let result = NSMutableAttributedString(string: "\n\n", attributes: bodyAttributes)
        if let sig = trimmedSignature(signature) {
            result.append(sig)
            result.append(NSAttributedString(string: "\n\n", attributes: bodyAttributes))
        }
        result.append(quote)
        return result
    }
}

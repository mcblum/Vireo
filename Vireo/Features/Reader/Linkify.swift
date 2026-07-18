import Foundation
#if canImport(SwiftSoup)
import SwiftSoup
#endif

/// Makes URLs typed as plain text clickable in the reader — `https://google.com`
/// in a plaintext email (or in an HTML email's text, outside any real `<a>`)
/// becomes a live link. Detection is NSDataDetector's link matcher (handles
/// `www.` and bare domains, trims trailing punctuation, maps emails → mailto).
/// Only http/https/mailto anchors are ever emitted; MailWebView routes those to
/// the default browser.
enum Linkify {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let allowedSchemes: Set<String> = ["http", "https", "mailto"]

    /// Plain text → escaped HTML with detected URLs wrapped in anchors. The
    /// display text stays exactly as typed (`www.foo.com` shows as typed; the
    /// href gets the detector's normalized `http://www.foo.com`). Drop-in
    /// replacement for a plain HTML-escape of the body.
    static func escapedLinkified(_ text: String) -> String {
        guard let detector else { return escaped(text) }
        let ns = text as NSString
        let matches = detector.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return escaped(text) }

        var out = ""
        var cursor = 0
        for match in matches {
            guard let url = match.url,
                  let scheme = url.scheme?.lowercased(),
                  allowedSchemes.contains(scheme) else { continue }
            if match.range.location > cursor {
                out += escaped(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            }
            let display = ns.substring(with: match.range)
            out += "<a href=\"\(attributeEscaped(url.absoluteString))\">\(escaped(display))</a>"
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            out += escaped(ns.substring(from: cursor))
        }
        return out
    }

    /// Sanitized HTML → same HTML with bare URLs in text nodes wrapped in
    /// anchors. Text already inside an `<a>` is left alone. Runs AFTER
    /// HTMLSanitizer (Reader mode), so the input is our clean allowlisted
    /// skeleton; anchors are built as SwiftSoup nodes, never string-spliced.
    static func linkify(inSanitizedHTML html: String) -> String {
        #if canImport(SwiftSoup)
        return HTMLGate.locked {
        guard let detector, let doc = try? SwiftSoup.parse(html), let body = doc.body() else { return html }
        // Serialize exactly what we built — pretty-printing inserts newlines and
        // indentation, which shifts rendered whitespace around the new anchors.
        doc.outputSettings().prettyPrint(pretty: false)
        // Collect first, mutate after — SwiftSoup traversal breaks if the tree
        // changes under it.
        var targets: [TextNode] = []
        collectTextNodes(of: body, into: &targets)
        for node in targets {
            let text = node.getWholeText()
            let ns = text as NSString
            let matches = detector.matches(in: text, range: NSRange(location: 0, length: ns.length))
                .filter { m in
                    guard let s = m.url?.scheme?.lowercased() else { return false }
                    return allowedSchemes.contains(s)
                }
            guard !matches.isEmpty else { continue }

            var replacements: [Node] = []
            var cursor = 0
            for match in matches {
                if match.range.location > cursor {
                    replacements.append(TextNode(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), nil))
                }
                let anchor = Element(Tag("a"), "")
                _ = try? anchor.attr("href", match.url?.absoluteString ?? "")
                _ = try? anchor.text(ns.substring(with: match.range))
                replacements.append(anchor)
                cursor = match.range.location + match.range.length
            }
            if cursor < ns.length {
                replacements.append(TextNode(ns.substring(from: cursor), nil))
            }
            for replacement in replacements {
                _ = try? node.before(replacement)
            }
            try? node.remove()
        }
        return (try? body.html()) ?? html
        }
        #else
        return html
        #endif
    }

    #if canImport(SwiftSoup)
    /// Depth-first text-node collection, skipping subtrees where linkifying is
    /// wrong: existing anchors (no double-linkify) and style/script (defense in
    /// depth — the sanitizer already strips them).
    private static func collectTextNodes(of node: Node, into out: inout [TextNode]) {
        if let el = node as? Element, ["a", "style", "script"].contains(el.tagName()) { return }
        for child in node.getChildNodes() {
            if let text = child as? TextNode {
                out.append(text)
            } else {
                collectTextNodes(of: child, into: &out)
            }
        }
    }
    #endif

    private static func escaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func attributeEscaped(_ s: String) -> String {
        escaped(s).replacingOccurrences(of: "\"", with: "&quot;")
    }
}

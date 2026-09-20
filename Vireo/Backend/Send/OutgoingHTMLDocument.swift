import Foundation

/// Decides how an outgoing HTML body becomes a `text/html` document.
///
/// The composer's own bodies are FRAGMENTS — `RichTextSerializer` emits
/// `<div>`/`<h1>`/`<ul>` with no wrapper — so Mailer has always supplied the
/// document around them. An HTML-mode draft (a designed template authored
/// outside Vireo) is usually the opposite: a complete document that already
/// carries its own `<head>` and `<style>`. Wrapping THAT in another
/// `<html><body>` produces nested documents, and the `<style>` block ends up
/// inside a `<body>` where several clients drop it — which is exactly the
/// styling the user wanted.
///
/// So: a body that already declares itself a document is passed through
/// untouched, and everything else keeps the wrapper it has always had. The
/// fragment wrapper is deliberately unchanged — every ordinary message goes out
/// byte-identical to before.
enum OutgoingHTMLDocument {
    /// True when `body` is already a complete HTML document rather than a
    /// fragment. Looks for an `<html` tag: `<!DOCTYPE>` alone isn't enough
    /// (a doctype with no html element still needs the wrapper), and a `<head>`
    /// without `<html>` is malformed either way.
    static func isCompleteDocument(_ body: String) -> Bool {
        guard let range = body.range(of: "<html", options: [.caseInsensitive]) else { return false }
        // Guard against the string appearing inside text rather than as a tag:
        // the character after "<html" must end the tag name.
        let after = range.upperBound
        guard after < body.endIndex else { return true }
        let next = body[after]
        return next == ">" || next.isWhitespace
    }

    /// The `text/html` part's payload for `body`.
    static func document(for body: String) -> String {
        isCompleteDocument(body) ? body : "<!DOCTYPE html><html><body>\(body)</body></html>"
    }
}

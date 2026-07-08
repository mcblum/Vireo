import Foundation
#if canImport(SwiftSoup)
import SwiftSoup
#endif

/// The heart of "beautiful rendering of shitty HTML".
///
/// We do NOT faithfully reproduce the sender's markup — we strip it to a safe,
/// semantic skeleton (allowlist) and let `reader.css` + Theme impose OUR look.
/// Remote content is additionally blocked at the network layer by MailWebView.
///
/// Uses SwiftSoup when available (the Xcode build); the no-Xcode dev harness
/// falls back to passing markup through (reader.css still forces readability).
enum HTMLSanitizer {
    struct Result {
        let html: String
        let blockedRemoteImageCount: Int
    }

    /// `stripQuotes` removes the quoted prior message (blockquotes, Gmail/Yahoo/
    /// Outlook quote containers) — used in the thread view, where each earlier
    /// message is already shown on its own.
    static func sanitize(_ rawHTML: String, allowRemoteImages: Bool = false, stripQuotes: Bool = false) -> Result {
        #if canImport(SwiftSoup)
        do {
            // Count remote images for a potential "load images" affordance.
            let parsed = try SwiftSoup.parse(rawHTML)
            let remoteImages = try parsed.select("img[src]").array().filter {
                (try? $0.attr("src").hasPrefix("http")) ?? false
            }.count

            if stripQuotes { try removeQuotes(from: parsed) }
            let source = stripQuotes ? ((try? parsed.body()?.html()) ?? rawHTML) : rawHTML

            // Allowlist: relaxed semantic tags + a few we want to keep.
            let allow = try Whitelist.relaxed()
                .addTags("hr", "u", "s", "strike", "del", "span", "div", "br")
                .addAttributes("a", "href")
                .addAttributes("img", "src", "alt")
            let cleaned = try SwiftSoup.clean(source, allow) ?? ""
            return Result(html: cleaned, blockedRemoteImageCount: remoteImages)
        } catch {
            return Result(html: rawHTML, blockedRemoteImageCount: 0)
        }
        #else
        // Dev fallback (no SwiftSoup): reader.css still neutralizes colors.
        return Result(html: rawHTML, blockedRemoteImageCount: 0)
        #endif
    }

    /// Strip quoted text from raw HTML without otherwise altering it (Original
    /// mode, thread view).
    static func stripQuotesHTML(_ html: String) -> String {
        #if canImport(SwiftSoup)
        guard let doc = try? SwiftSoup.parse(html) else { return html }
        try? removeQuotes(from: doc)
        return (try? doc.body()?.html()) ?? html
        #else
        return html
        #endif
    }

    /// HTML → readable plain text, for quoting in replies. Uses SwiftSoup (fast,
    /// pure-Swift) — NOT `NSAttributedString(html:)`, which is WebKit-backed,
    /// main-thread, and can hang for seconds on big marketing emails.
    static func plainText(from html: String) -> String {
        #if canImport(SwiftSoup)
        guard let doc = try? SwiftSoup.parse(html) else { return strippedTags(html) }
        // Mark line breaks before extraction: SwiftSoup's `text()` collapses
        // whitespace, so insert a non-whitespace sentinel that survives, then
        // turn it into newlines. (<br> and block-element ends become breaks.)
        let nl = "\u{0001}"
        try? doc.select("br").after(nl)
        try? doc.select("p, div, li, tr, h1, h2, h3, h4, h5, h6, blockquote").after(nl)
        let collapsed = (try? doc.text()) ?? strippedTags(html)
        var text = collapsed
            .replacingOccurrences(of: " \(nl)", with: nl)
            .replacingOccurrences(of: "\(nl) ", with: nl)
            .replacingOccurrences(of: nl, with: "\n")
        text = text.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
        #else
        return strippedTags(html)
        #endif
    }

    /// Bare-bones tag strip (dev harness / parse failure fallback).
    private static func strippedTags(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    }

    /// Plaintext: drop everything from the first quote marker / attribution /
    /// signature line, then trim trailing blank lines.
    static func stripQuotesPlaintext(_ text: String) -> String {
        var kept: [String] = []
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(">") { break }     // quoted reply
            if isCruftLine(trimmed) { break }       // attribution / mobile signature
            kept.append(line)
        }
        while let last = kept.last, last.trimmingCharacters(in: .whitespaces).isEmpty { kept.removeLast() }
        return kept.joined(separator: "\n")
    }

    /// Whole-line email cruft: quote attributions ("… wrote:") and mobile/app
    /// signatures ("Sent from my iPhone", "Get Outlook for iOS"). Deliberately
    /// does NOT match forwarded-message headers ("From:" / "Original Message") —
    /// those wrap real content the reader wants to keep.
    private static let cruftPatterns: [NSRegularExpression] = {
        let bodies = [
            #"on\s.+\swrote:"#,            // "On <date>, <name> … wrote:"
            #".{1,80}\swrote\son\s.+:"#,   // "<name> wrote on <date>:"
            #"sent from my\s.+"#,          // "Sent from my iPhone"
            #"get outlook for\s.+"#,       // "Get Outlook for iOS"
            #"sent via\s.+"#,
        ]
        return bodies.compactMap {
            try? NSRegularExpression(pattern: "^\\s*(\($0))\\s*$", options: [.caseInsensitive])
        }
    }()

    private static func isCruftLine(_ line: String) -> Bool {
        let r = NSRange(line.startIndex..., in: line)
        return cruftPatterns.contains { $0.firstMatch(in: line, range: r) != nil }
    }

    #if canImport(SwiftSoup)
    /// Quote containers across the common mail clients.
    private static let quoteSelectors = [
        "blockquote",                 // Apple Mail (type=cite), generic
        ".gmail_quote",               // Gmail (wraps attribution + blockquote)
        "[type=cite]",
        ".yahoo_quoted",              // Yahoo
        "div[id^=divRplyFwdMsg]",     // Outlook / Outlook.com
        ".moz-cite-prefix",           // Thunderbird attribution
    ]

    private static func removeQuotes(from doc: Document) throws {
        for selector in quoteSelectors {
            try doc.select(selector).remove()
        }
        // Some clients (Postbox, Apple Mail) put the "On … wrote:" attribution — or
        // a mobile signature — in a sibling element, NOT inside the blockquote.
        // Remove any element that is JUST one of those cruft lines.
        for el in try doc.select("div, p, span").array() {
            let text = ((try? el.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count < 160 else { continue }
            if isCruftLine(text) { try? el.remove() }
        }
        try removeTrailingBlanks(from: doc)
    }

    /// Trim trailing empty blocks / `<br>`s left at the end of the message (the
    /// "bunch of blank space at the bottom"). Keeps anything with real content
    /// (text, images, rules, tables).
    private static func removeTrailingBlanks(from doc: Document) throws {
        guard let body = try? doc.body() else { return }
        while let last = body.children().array().last {
            let text = ((try? last.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let noMedia = ((try? last.select("img, hr, table").array().isEmpty) ?? true)
            let blankTag = ["br", "p", "div", "span"].contains(last.tagName())
            if text.isEmpty, noMedia, blankTag { try? last.remove() } else { break }
        }
    }
    #endif
}

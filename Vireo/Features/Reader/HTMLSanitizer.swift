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
            return try HTMLGate.locked {
                let parsed = try SwiftSoup.parse(rawHTML)
                // Protocol-relative sources (`//cdn…`) are legal HTML the old
                // clean() pass silently STRIPPED (no base URI to resolve
                // against) — the img survived with no src, rendering nothing.
                // Normalize to https before anything else looks at them.
                for img in try parsed.select("img[src], source[srcset]").array() {
                    for attr in ["src", "srcset"] {
                        let v = (try? img.attr(attr)) ?? ""
                        if v.hasPrefix("//") { try img.attr(attr, "https:" + v) }
                    }
                }

                if stripQuotes { try removeQuotes(from: parsed) }
                try linearize(parsed)

                // Collect remote images AFTER linearize, so removed
                // hidden/spacer images neither count nor draw placeholders.
                let remote = try parsed.select("img[src]").array().filter {
                    (try? $0.attr("src").hasPrefix("http")) ?? false
                }
                if !allowRemoteImages {
                    // The network layer hard-blocks these anyway — but a
                    // blocked img renders as a ZERO-SIZE box, so the user saw
                    // nothing and had no idea anything was missing. Substitute
                    // a visible placeholder (styled by reader.css); Load
                    // Images re-sanitizes with allowRemoteImages true.
                    for img in remote {
                        let ph = try parsed.createElement("div")
                        try ph.addClass("vireo-blocked-img")
                        try ph.text("Image blocked — use Load Images to show it")
                        try img.replaceWith(ph)
                    }
                }
                let source = (try? parsed.body()?.html()) ?? rawHTML

                // Allowlist: relaxed semantic tags + a few we want to keep.
                let allow = try Whitelist.relaxed()
                    .addTags("hr", "u", "s", "strike", "del", "span", "div", "br",
                             "picture", "source")
                    .addAttributes("a", "href")
                    .addAttributes("img", "src", "alt", "srcset", "sizes")
                    .addAttributes("source", "srcset", "sizes", "type", "media")
                    .addAttributes("div", "class")
                    // relaxed() limits img src to http/https: data: carries the
                    // resolved inline (cid:) images ReaderHTML embeds, and bare
                    // cid: survives so an unresolvable part shows a broken
                    // image rather than silently vanishing.
                    .addProtocols("img", "src", "data", "cid")
                // The base URI matters: without one, SwiftSoup's protocol check
                // removes any src it can't resolve to an absolute URL. The
                // host is deliberately unresolvable — it exists only so the
                // attribute SURVIVES (srcset isn't protocol-checked; the
                // network rule list is the real enforcement layer).
                let cleaned = try SwiftSoup.clean(source, "https://invalid.invalid/", allow) ?? ""
                return Result(html: cleaned, blockedRemoteImageCount: remote.count)
            }
        } catch {
            return Result(html: rawHTML, blockedRemoteImageCount: 0)
        }
        #else
        // Dev fallback (no SwiftSoup): reader.css still neutralizes colors.
        return Result(html: rawHTML, blockedRemoteImageCount: 0)
        #endif
    }

    /// Prepare an original message's HTML for FORWARDING. A forward must go out
    /// as received — sanitize()/plainText() are view-only passes and must never
    /// shape outgoing mail. Only scripts are dropped (mail clients won't run
    /// them; they just trip spam filters), and `<style>` blocks in the head are
    /// hoisted into the fragment so the original's look survives being embedded
    /// in the outgoing body.
    static func forwardableHTML(_ rawHTML: String) -> String {
        #if canImport(SwiftSoup)
        return HTMLGate.locked {
            guard let doc = try? SwiftSoup.parse(rawHTML) else { return rawHTML }
            try? doc.select("script").remove()
            let headStyles = ((try? doc.head()?.select("style").array()) ?? [])
                .compactMap { try? $0.outerHtml() }
                .joined()
            let body = (try? doc.body()?.html()) ?? rawHTML
            return headStyles + body
        }
        #else
        return rawHTML
        #endif
    }

    /// Strip quoted text from raw HTML without otherwise altering it (Original
    /// mode, thread view).
    static func stripQuotesHTML(_ html: String) -> String {
        #if canImport(SwiftSoup)
        return HTMLGate.locked {
            guard let doc = try? SwiftSoup.parse(html) else { return html }
            try? removeQuotes(from: doc)
            return (try? doc.body()?.html()) ?? html
        }
        #else
        return html
        #endif
    }

    /// HTML → readable plain text, for quoting in replies. Uses SwiftSoup (fast,
    /// pure-Swift) — NOT `NSAttributedString(html:)`, which is WebKit-backed,
    /// main-thread, and can hang for seconds on big marketing emails.
    static func plainText(from html: String) -> String {
        #if canImport(SwiftSoup)
        let collapsed: String = HTMLGate.locked {
            guard let doc = try? SwiftSoup.parse(html) else { return strippedTags(html) }
            // Mark line breaks before extraction: SwiftSoup's `text()` collapses
            // whitespace, so insert a non-whitespace sentinel that survives, then
            // turn it into newlines. (<br> and block-element ends become breaks.)
            try? doc.select("br").after(nl)
            try? doc.select("p, div, li, tr, h1, h2, h3, h4, h5, h6, blockquote").after(nl)
            return (try? doc.text()) ?? strippedTags(html)
        }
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

    /// Line-break sentinel `plainText` plants before extraction (see above).
    private static let nl = "\u{0001}"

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
    ///
    /// Attributions and signatures are separate lists because they behave
    /// differently in the HTML stripper: an attribution can mark the START of an
    /// unmarked quote (everything after it goes), a signature is only ever a
    /// single line to remove in place.
    private static func compileCruft(_ bodies: [String]) -> [NSRegularExpression] {
        bodies.compactMap {
            try? NSRegularExpression(pattern: "^\\s*(\($0))\\s*$", options: [.caseInsensitive])
        }
    }

    private static let attributionPatterns: [NSRegularExpression] = compileCruft([
        #"on\s.+\swrote:"#,            // "On <date>, <name> … wrote:"
        #".{1,80}\swrote\son\s.+:"#,   // "<name> wrote on <date>:"
    ])

    private static let signaturePatterns: [NSRegularExpression] = compileCruft([
        #"sent from my\s.+"#,          // "Sent from my iPhone"
        #"get outlook for\s.+"#,       // "Get Outlook for iOS"
        // Capped at three words ("Sent via Superhuman", "Sent via mobile
        // device") — the old `.+` matched any sentence starting "Sent via"
        // and, with the missing media guard below, once deleted an image
        // living in the same div.
        #"sent via\s\S+(\s\S+){0,2}"#,
    ])

    private static func matchesAny(_ line: String, _ patterns: [NSRegularExpression]) -> Bool {
        let r = NSRange(line.startIndex..., in: line)
        return patterns.contains { $0.firstMatch(in: line, range: r) != nil }
    }

    private static func isCruftLine(_ line: String) -> Bool {
        matchesAny(line, attributionPatterns) || matchesAny(line, signaturePatterns)
    }

    // MARK: - Reader linearization (pre-clean pass)
    //
    // clean() strips attributes WITHOUT interpreting them, which has two ugly
    // consequences for marketing mail (field find 2026-08-01, VCA + Stripe):
    // text hidden with inline styles — preview "preheader" copy, repeated a
    // dozen times — UNHIDES, because the style is gone but the text isn't;
    // and multi-column table scaffolding survives as a ghost grid of stranded
    // cells and voids. This pass runs on the parsed doc while the styles are
    // still visible: remove what the sender hid, flatten what was scaffolding,
    // and let reader.css lay out one clean column. View-only, like sanitize()
    // itself — forwardableHTML/stripQuotesHTML (Original mode) never call it.

    /// Inline-style declarations that hide an element in every real client.
    /// Pure + test-pinned (ReaderLinearizeTests).
    static func isHiddenStyle(_ style: String) -> Bool {
        declarations(of: style).contains { hides(prop: $0.prop, value: $0.value) }
    }

    /// `color: transparent` hides TEXT but not images — handled separately so
    /// an image wrapped in a transparent-text container isn't thrown away.
    static func hidesTextColor(_ style: String) -> Bool {
        declarations(of: style).contains { $0.prop == "color" && $0.value.hasPrefix("transparent") }
    }

    /// Hidden SOLELY by the zero-font clause — the one hiding technique that
    /// is also a layout idiom: MJML wraps every content column in
    /// `font-size:0px` to collapse inter-cell whitespace, with the real text
    /// resetting its own size inside. Such a wrapper must only be removed
    /// when nothing inside restores a visible size (see
    /// `removeHiddenElements`; 2026-08-10 field find — the Anthropic sign-in
    /// mail carried 22 of these and rendered 100% blank).
    static func zeroFontOnly(_ style: String) -> Bool {
        let hiding = declarations(of: style).filter { hides(prop: $0.prop, value: $0.value) }
        return !hiding.isEmpty && hiding.allSatisfy { $0.prop == "font-size" }
    }

    private static func declarations(of style: String) -> [(prop: String, value: String)] {
        style.lowercased().components(separatedBy: ";").compactMap { decl in
            let parts = decl.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            return (parts[0].trimmingCharacters(in: .whitespaces),
                    parts[1].trimmingCharacters(in: .whitespaces))
        }
    }

    private static func hides(prop: String, value: String) -> Bool {
        switch prop {
        case "display":     return value.hasPrefix("none")
        case "visibility":  return value.hasPrefix("hidden")
        case "mso-hide":    return value.hasPrefix("all")
        case "opacity":     return leadingNumber(value) == 0
        case "max-height", "height":
            return leadingNumber(value) == 0
        case "font-size":
            guard let n = leadingNumber(value) else { return false }
            return n == 0 || (n <= 1 && value.contains("px"))
        case "text-indent":
            guard let n = leadingNumber(value) else { return false }
            return n <= -999
        default:            return false
        }
    }

    private static func leadingNumber(_ value: String) -> Double? {
        let prefix = value.prefix { "-0123456789.".contains($0) }
        guard !prefix.isEmpty else { return nil }
        return Double(prefix) ?? Double(prefix.hasPrefix(".") ? "0\(prefix)" : "")
    }

    /// Top-level `selector { body }` rules of a stylesheet, comments removed,
    /// at-rule blocks (@media …) skipped WHOLE: responsive templates hide one
    /// variant in the default rules and the OTHER inside @media — honor only
    /// the default, or both variants die and the message goes blank.
    /// Pure + test-pinned.
    static func topLevelCSSRules(_ css: String) -> [(selectors: String, body: String)] {
        let stripped = css.replacingOccurrences(
            of: "(?s)/\\*.*?\\*/", with: "", options: .regularExpression)
        var out: [(selectors: String, body: String)] = []
        var selector = ""
        var body = ""
        var depth = 0
        var skippingAtRule = false
        for ch in stripped {
            if depth == 0 {
                switch ch {
                case "{":
                    depth = 1
                    skippingAtRule = selector
                        .trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("@")
                    body = ""
                case "}", ";": selector = ""   // stray brace / @import line
                default: selector.append(ch)
                }
            } else {
                switch ch {
                case "{":
                    depth += 1
                    if !skippingAtRule { body.append(ch) }
                case "}":
                    depth -= 1
                    if depth == 0 {
                        if !skippingAtRule { out.append((selector, body)) }
                        selector = ""
                    } else if !skippingAtRule { body.append(ch) }
                default:
                    if !skippingAtRule { body.append(ch) }
                }
            }
        }
        return out
    }

    /// Bare `.class` / `#id` selectors that a `<style>` block hides
    /// unconditionally. Only the unambiguous declarations count here
    /// (display:none / visibility:hidden / mso-hide) — stylesheet font-size
    /// or color rules are too broad to treat as hiding.
    static func hiddenSelectors(inCSS css: String) -> [String] {
        var found: [String] = []
        for rule in topLevelCSSRules(css) {
            let hidden = declarations(of: rule.body).contains {
                ($0.prop == "display" && $0.value.hasPrefix("none"))
                    || ($0.prop == "visibility" && $0.value.hasPrefix("hidden"))
                    || ($0.prop == "mso-hide" && $0.value.hasPrefix("all"))
            }
            guard hidden else { continue }
            for raw in rule.selectors.split(separator: ",") {
                let sel = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard sel.count > 1, sel.hasPrefix(".") || sel.hasPrefix("#") else { continue }
                let name = sel.dropFirst()
                let isSimple = name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
                if isSimple, !found.contains(sel) { found.append(sel) }
            }
        }
        return found
    }

    #if canImport(SwiftSoup)
    private static func linearize(_ doc: Document) throws {
        try removeHiddenElements(from: doc)
        try removeInvisiblePadding(from: doc)
        try removeSpacerImages(from: doc)
        try flattenLayoutTables(in: doc)
        // Kept (data) tables size to their content — the sender's fixed pixel
        // widths are what strand text in ghost columns.
        for el in try doc.select("table[width], td[width], th[width], col[width], colgroup[width]").array() {
            try? el.removeAttr("width")
        }
    }

    private static func removeHiddenElements(from doc: Document) throws {
        try doc.select("[hidden]").remove()
        for el in try doc.select("[style]").array() {
            let style = (try? el.attr("style")) ?? ""
            if isHiddenStyle(style) {
                // A zero-font WRAPPER whose descendants restore a visible
                // size is the MJML column idiom, not hiding — keep it.
                // Zero-font with nothing restoring inside is preheader ink.
                if zeroFontOnly(style), restoresFontSize(el) { continue }
                try? el.remove(); continue
            }
            if hidesTextColor(style), ((try? el.select("img").array()) ?? []).isEmpty {
                try? el.remove()
            }
        }
        let css = ((try? doc.select("style").array()) ?? [])
            .map { $0.data() }.joined(separator: "\n")
        for selector in hiddenSelectors(inCSS: css) {
            try? doc.select(selector).remove()
        }
    }

    /// Whether any DESCENDANT declares its own visible font size — what
    /// separates an MJML column wrapper (keep) from preheader ink (remove).
    private static func restoresFontSize(_ el: Element) -> Bool {
        let candidates = (try? el.select("[style*=font-size]").array()) ?? []
        for child in candidates where child !== el {
            let style = (try? child.attr("style")) ?? ""
            let restores = declarations(of: style).contains {
                $0.prop == "font-size" && !hides(prop: $0.prop, value: $0.value)
            }
            if restores { return true }
        }
        return false
    }

    /// Preheader padding: long runs of zero-width/invisible characters
    /// (`&zwnj;&nbsp;` chains, U+034F, soft hyphens) that pad the inbox
    /// preview. A text node that is ONLY invisible ink is removed so it can't
    /// open phantom gaps; short whitespace nodes stay (they're real spacing).
    private static let invisibleInk = CharacterSet(
        charactersIn: "\u{00A0}\u{00AD}\u{034F}\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}"
    ).union(.whitespacesAndNewlines)

    private static func removeInvisiblePadding(from doc: Document) throws {
        for el in try doc.select("*").array() {
            for node in el.getChildNodes() {
                guard let textNode = node as? TextNode else { continue }
                let text = textNode.getWholeText()
                guard text.count > 8 else { continue }
                if text.unicodeScalars.allSatisfy({ invisibleInk.contains($0) }) {
                    try? textNode.remove()
                }
            }
        }
    }

    /// 1×1 trackers and shim/spacer images only reserve ghost space (remote
    /// loads are blocked anyway) — remove them outright.
    private static func removeSpacerImages(from doc: Document) throws {
        for img in try doc.select("img").array() {
            let w = Int((try? img.attr("width")) ?? "")
            let h = Int((try? img.attr("height")) ?? "")
            if (w != nil && w! <= 3) || (h != nil && h! <= 3) { try? img.remove() }
        }
    }

    /// A table is SCAFFOLDING (not data) when it says so (role=presentation),
    /// when it nests other tables, when it has no real grid (≤1 row or ≤1
    /// column), or when its cells hold block content (images, headings,
    /// multiple paragraphs). Data tables — anything with th/caption, or a
    /// real grid of short text — keep their rows and columns.
    static func isLayoutTable(_ table: Element) throws -> Bool {
        if ((try? table.attr("role")) ?? "").lowercased() == "presentation" { return true }
        if !(try table.select("th, caption").array().isEmpty) { return false }
        if try table.select("table").array().count > 1 { return true }   // self + nested
        let rows = try table.select("tr").array()
        let maxCells = rows.map { (try? $0.select("td").array().count) ?? 0 }.max() ?? 0
        if rows.count <= 1 || maxCells <= 1 { return true }
        for cell in try table.select("td").array() {
            if !(try cell.select("img, h1, h2, h3, h4, h5, h6").array().isEmpty) { return true }
            if try cell.select("p, div").array().count > 1 { return true }
        }
        return false
    }

    private static func flattenLayoutTables(in doc: Document) throws {
        // Fixpoint: each pass unwraps every layout table currently attached;
        // unwrapping an outer table re-exposes nested ones for the next pass.
        // Bounded — every unwrap permanently removes a table element.
        while true {
            var unwrappedAny = false
            for table in try doc.select("table").array() {
                guard table.parent() != nil else { continue }   // dropped with an empty cell
                guard try isLayoutTable(table) else { continue }
                try unwrapTable(table)
                unwrappedAny = true
            }
            if !unwrappedAny { return }
        }
    }

    /// Replace a scaffolding table with its cells' content in document order —
    /// each cell becomes a `<div>`; spacer cells (no text, no media) drop.
    private static func unwrapTable(_ table: Element) throws {
        for cell in try ownCells(of: table) {
            let text = ((try? cell.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let media = ((try? cell.select("img, hr, table").array()) ?? [])
            guard !text.isEmpty || !media.isEmpty else { continue }
            let div = Element(try Tag.valueOf("div"), "")
            for child in Array(cell.getChildNodes()) { try div.appendChild(child) }
            try table.before(div)
        }
        try table.remove()
    }

    /// Whether a SANITIZED reader body has anything to actually show: real
    /// text (alt attributes don't count — they only render when an image
    /// loads and fails), or an image that will render NOW (inline data:/cid:
    /// always; remote only when loading is allowed). False → ReaderView shows
    /// the no-content fallback instead of a blank page (image-only marketing
    /// mail with remote images blocked is the canonical case).
    static func hasVisibleContent(_ sanitizedHTML: String, allowRemoteImages: Bool) -> Bool {
        return HTMLGate.locked {
            guard let doc = try? SwiftSoup.parse(sanitizedHTML) else { return true }
            // Blocked-image placeholders are chrome, not content: sanitize()
            // substitutes a visible "Image blocked" div per blocked remote
            // image, and a page of NOTHING but those notices is exactly the
            // blank page this fallback exists for.
            for ph in (try? doc.select("div.vireo-blocked-img").array()) ?? [] {
                try? ph.remove()
            }
            let text = ((try? doc.text()) ?? "")
            if text.unicodeScalars.contains(where: { !invisibleInk.contains($0) }) { return true }
            let images = (try? doc.select("img[src]").array()) ?? []
            if allowRemoteImages { return !images.isEmpty }
            return images.contains { img in
                let src = (try? img.attr("src")) ?? ""
                return src.hasPrefix("data:") || src.hasPrefix("cid:")
            }
        }
    }

    /// The table's own cells — those whose NEAREST ancestor table is this one
    /// (a nested table's cells travel with their own table).
    private static func ownCells(of table: Element) throws -> [Element] {
        try table.select("td, th").array().filter { cell in
            var node: Element? = cell.parent()
            while let n = node {
                if n === table { return true }
                if n.tagName() == "table" { return false }
                node = n.parent()
            }
            return false
        }
    }
    #else
    /// Dev harness (no SwiftSoup): never claim emptiness we can't verify.
    static func hasVisibleContent(_ sanitizedHTML: String, allowRemoteImages: Bool) -> Bool { true }
    #endif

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
        // MUST run before the container pass: it decides whether to truncate by
        // looking at what follows the attribution, and that evidence is gone
        // once the containers are removed.
        try truncateAtUnmarkedAttribution(in: doc)
        for selector in quoteSelectors {
            try doc.select(selector).remove()
        }
        // Some clients (Postbox, Apple Mail) put the "On … wrote:" attribution — or
        // a mobile signature — in a sibling element, NOT inside the blockquote.
        // Remove any element that is JUST one of those cruft lines. The media
        // guard mirrors removeTrailingBlanks: `el.text()` can't see an <img>,
        // so a "Sent from my iPhone" div CARRYING the photo used to take the
        // photo with it (2026-08-03 image audit).
        for el in try doc.select("div, p, span").array() {
            let text = ((try? el.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count < 160 else { continue }
            let noMedia = ((try? el.select("img, hr, table").array().isEmpty) ?? true)
            if isCruftLine(text), noMedia { try? el.remove() }
        }
        try removeTrailingBlanks(from: doc)
    }

    /// iPhone Mail sometimes pastes the quoted message as bare `<div>`s after
    /// the "On … wrote:" attribution, with NO quote container the selectors can
    /// catch (field find 2026-07-16: Matt's own reply fully visible in the
    /// thread view). When the attribution's next content is NOT a marked quote
    /// container, everything after it IS the quote — remove it all. When a
    /// marked container follows, leave it to the selector pass: that protects
    /// bottom-posted replies, where real content follows the blockquote.
    private static func truncateAtUnmarkedAttribution(in doc: Document) throws {
        let containers = quoteSelectors.joined(separator: ", ")
        for el in try doc.select("div, p, span").array() {
            let text = ((try? el.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count < 160, matchesAny(text, attributionPatterns) else { continue }
            // Inside a marked container (e.g. Gmail's attribution div lives in
            // .gmail_quote) → the selector pass removes the whole thing.
            if el.parents().contains(where: { (try? $0.iS(containers)) == true }) { return }
            guard let next = nextContent(after: el) else { return }
            if let nextEl = next as? Element, (try? nextEl.iS(containers)) == true { return }
            // Refuse to truncate ACROSS an image: this pass is a heuristic for
            // unmarked bare-div quotes, and a misfire that eats a photo is far
            // worse than a visible quote (2026-08-03 image audit). Marked
            // containers still strip normally via the selector pass.
            if followingContainsImage(el) { return }
            try removeSelfAndFollowing(el)
            return
        }
    }

    /// Does anything AFTER `el` in document order contain an <img>? Walks the
    /// same region `removeSelfAndFollowing` would delete.
    private static func followingContainsImage(_ el: Element) -> Bool {
        var node: Node? = el
        while let n = node, n.nodeName() != "body", n.nodeName() != "#root" {
            var sib = n.nextSibling()
            while let s = sib {
                if let e = s as? Element,
                   e.tagName() == "img" || ((try? e.select("img").array().isEmpty) == false) {
                    return true
                }
                sib = s.nextSibling()
            }
            node = n.parent()
        }
        return false
    }

    /// The next node with visible content after `el` in document order (following
    /// siblings, climbing out of exhausted ancestors). Skips blank text, `<br>`s,
    /// and empty blocks.
    private static func nextContent(after el: Element) -> Node? {
        var node: Node = el
        while true {
            if let sib = node.nextSibling() {
                node = sib
            } else if let parent = node.parent(), parent.nodeName() != "#root", parent.nodeName() != "body" {
                node = parent
                continue   // re-loop to take the parent's next sibling, not the parent itself
            } else {
                return nil
            }
            if let t = node as? TextNode {
                if !t.text().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return node }
                continue
            }
            guard let e = node as? Element else { continue }
            if e.tagName() == "br" { continue }
            let text = ((try? e.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let noMedia = ((try? e.select("img, hr, table").array().isEmpty) ?? true)
            if text.isEmpty, noMedia { continue }
            return node
        }
    }

    /// Remove `el` and everything after it in document order (its following
    /// siblings, then each ancestor's following siblings, up to `<body>`).
    private static func removeSelfAndFollowing(_ el: Element) throws {
        var node: Node? = el
        while let n = node, n.nodeName() != "body", n.nodeName() != "#root" {
            let parent = n.parent()
            while let sib = n.nextSibling() { try sib.remove() }
            node = parent
        }
        try el.remove()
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

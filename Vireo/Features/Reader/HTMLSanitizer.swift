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

    /// `stripQuotes` COLLAPSES the quoted prior message (blockquotes, Gmail/
    /// Yahoo/Outlook quote containers) behind a "Show quoted message" chip —
    /// used in reader mode, where the history is noise until asked for. Quote
    /// content is wrapped, never deleted (0.0.70: a deleted forward body read
    /// as "there is nothing there"); forwarded containers render as a visible
    /// card instead of collapsing (`subject` feeds the forward classifier).
    /// `preExpandDominantQuote` false skips the E3 proportionality guard —
    /// the conversation view passes false because the quoted history is
    /// redundant there (the prior messages render right above; 0.0.73 field
    /// find: every short "Confirmed" reply in a thread opened its whole
    /// chain pre-expanded).
    static func sanitize(_ rawHTML: String, allowRemoteImages: Bool = false, stripQuotes: Bool = false,
                         subject: String = "", preExpandDominantQuote: Bool = true) -> Result {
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

                if stripQuotes {
                    try collapseQuotes(from: parsed,
                                       subjectIsForward: subjectIndicatesForward(subject),
                                       subjectIsReply: subjectIndicatesReply(subject))
                }
                try linearize(parsed)
                // The proportionality guard measures AFTER linearize so hidden
                // preheader ink and spacer images don't inflate either side.
                if stripQuotes, preExpandDominantQuote { try applyQuoteProportionality(in: parsed) }

                // Collect remote images AFTER linearize, so removed
                // hidden/spacer images neither count nor draw placeholders.
                let remote = try parsed.select("img[src]").array().filter {
                    (try? $0.attr("src").hasPrefix("http")) ?? false
                }
                if !allowRemoteImages {
                    // The network layer hard-blocks these anyway — but a
                    // blocked img renders as a ZERO-SIZE box, so the user saw
                    // nothing and had no idea anything was missing. Substitute
                    // a MINIMAL placeholder sized per `BlockedImagePlaceholder`
                    // (0.0.76: the old placeholder was one full-bleed dashed
                    // slab for every blocked image regardless of size — a
                    // tracking pixel and a hero banner drew the same box).
                    // Load Images re-sanitizes with allowRemoteImages true.
                    for img in remote {
                        switch BlockedImagePlaceholder.decide(blockedImageInfo(for: img)) {
                        case .none:
                            try img.remove()
                        case .sized(let w, let h):
                            let ph = try parsed.createElement("div")
                            try ph.addClass("vireo-blocked-img")
                            try ph.addClass("vireo-blocked-img--sized")
                            try ph.attr("style", "width:\(Int(w))px;height:\(Int(h))px")
                            try ph.attr("title", "Image blocked — use Load Images to show it")
                            try img.replaceWith(ph)
                        case .capped(let h):
                            let ph = try parsed.createElement("div")
                            try ph.addClass("vireo-blocked-img")
                            try ph.addClass("vireo-blocked-img--capped")
                            try ph.attr("style", "height:\(Int(h))px")
                            try ph.text("Image blocked")
                            try ph.attr("title", "Use Load Images to show it")
                            try img.replaceWith(ph)
                        }
                    }
                }
                let source = (try? parsed.body()?.html()) ?? rawHTML

                // Allowlist: relaxed semantic tags + a few we want to keep.
                let allow = try Whitelist.relaxed()
                    .addTags("hr", "u", "s", "strike", "del", "span", "div", "br",
                             "picture", "source", "details", "summary")
                    // Forward-card "Open in New Window" links: class for the
                    // pill styling, the pmfwd protocol so the href survives
                    // (relaxed() otherwise limits a[href] to web schemes).
                    // Sender-authored pmfwd links survive too — harmless:
                    // strict-Int parse, and the target is one of their own
                    // message's sanitized cards (see MailWebView.clickAction).
                    .addAttributes("a", "href", "class")
                    .addProtocols("a", "href", "pmfwd")
                    // The quote-collapse wrapper (`details.vireo-quote`) and
                    // its pre-expanded state (E3 proportionality guard).
                    .addAttributes("details", "class", "open")
                    .addAttributes("img", "src", "alt", "srcset", "sizes")
                    .addAttributes("source", "srcset", "sizes", "type", "media")
                    .addAttributes("div", "class", "style", "title")
                    // `style` on a div is otherwise always stripped (the file's
                    // "OUR look, not the sender's" rule) — width/height ONLY,
                    // so the blocked-image placeholder (BlockedImagePlaceholder)
                    // can size its box to the source image's declared
                    // dimensions. SwiftSoup sanitizes the VALUE too (rejects
                    // url()/expression()/@import), so this can't smuggle
                    // sender styling back in.
                    .addCSSProperties("div", "width", "height")
                    // A sender's `white-space: nowrap` on a report table's numeric/
                    // timing cell is real information ("don't wrap this value") —
                    // ONLY that one property survives (0.0.76 design review: report
                    // tables read as cramped when numeric columns re-wrapped mid-value).
                    .addAttributes("td", "style")
                    .addAttributes("th", "style")
                    .addCSSProperties("td", "white-space")
                    .addCSSProperties("th", "white-space")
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

    /// Collapse quoted text in raw HTML without otherwise altering it — the
    /// display path that skips the full reader restyle. Same wrap-never-delete
    /// semantics as `sanitize(stripQuotes: true)`.
    static func stripQuotesHTML(_ html: String, subject: String = "",
                                preExpandDominantQuote: Bool = true) -> String {
        #if canImport(SwiftSoup)
        return HTMLGate.locked {
            guard let doc = try? SwiftSoup.parse(html) else { return html }
            try? collapseQuotes(from: doc, subjectIsForward: subjectIndicatesForward(subject),
                                subjectIsReply: subjectIndicatesReply(subject))
            if preExpandDominantQuote { try? applyQuoteProportionality(in: doc) }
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
    /// signature line, then trim trailing blank lines. Compose-side helper
    /// (reply quoting); the READER uses `splitPlaintextForDisplay`, which
    /// keeps what this drops.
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

    /// A plaintext body carved for DISPLAY (E6): `visible` renders as the
    /// message, `forwarded` (a forward marker and everything after it) renders
    /// as a forward card, `collapsed` (a reply-quote tail) collapses behind
    /// the quote chip. A forward marker that comes BEFORE the first quoted /
    /// attribution line protects everything from the marker on — a `>`-quoted
    /// forward is content, not history.
    struct PlaintextDisplaySplit: Equatable {
        var visible: String
        var forwarded: String? = nil
        var collapsed: String? = nil
    }

    static func splitPlaintextForDisplay(_ text: String) -> PlaintextDisplaySplit {
        let lines = text.components(separatedBy: .newlines)
        for (i, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if matchesAny(trimmed, forwardMarkerLinePatterns) {
                return PlaintextDisplaySplit(
                    visible: trimmedTrailingBlanks(Array(lines[..<i])),
                    forwarded: Array(lines[i...]).joined(separator: "\n"))
            }
            if trimmed.hasPrefix(">") || isCruftLine(trimmed) {
                let tail = Array(lines[i...]).joined(separator: "\n")
                return PlaintextDisplaySplit(
                    visible: trimmedTrailingBlanks(Array(lines[..<i])),
                    collapsed: tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : tail)
            }
        }
        return PlaintextDisplaySplit(visible: text)
    }

    private static func trimmedTrailingBlanks(_ lines: [String]) -> String {
        var kept = lines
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

    // MARK: - Forward classification (E2)

    /// A subject whose prefix says "this is a forward" — one of the three
    /// signals that make a quote container render as a forward card instead
    /// of collapsing (case-insensitive: Fwd: / FW: / Fw:).
    static func subjectIndicatesForward(_ subject: String) -> Bool {
        let t = subject.trimmingCharacters(in: .whitespaces).lowercased()
        return t.hasPrefix("fwd:") || t.hasPrefix("fw:")
    }

    /// A subject whose prefix says "this is a reply" (case-insensitive:
    /// Re: plus the common locale variants). Used to disambiguate Outlook's
    /// `divRplyFwdMsg` container, which is the SAME element for replies and
    /// forwards — the subject is the only reliable tiebreak.
    static func subjectIndicatesReply(_ subject: String) -> Bool {
        let t = subject.trimmingCharacters(in: .whitespaces).lowercased()
        return ["re:", "aw:", "sv:", "antw:", "res:"].contains { t.hasPrefix($0) }
    }

    /// Forward markers across the common clients, plus common locale variants.
    /// One body list, compiled two ways: whole-line (a marker standing alone —
    /// plaintext lines, a marker-only sibling div) and prefix (a container
    /// whose text STARTS with the marker, e.g. Gmail's `.gmail_quote`).
    private static let forwardMarkerBodies: [String] = [
        #"begin forwarded message:?"#,                     // Apple Mail
        #"-{2,}\s*forwarded message\s*-{2,}"#,             // Gmail / Yahoo / Thunderbird
        #"-{2,}\s*original message\s*-{2,}"#,              // Outlook (classic)
        #"anfang der weitergeleiteten (nachricht|e-?mail):?"#,   // Apple Mail (de)
        #"début du message réexpédié\s*:?"#,               // Apple Mail (fr)
        #"inicio del mensaje reenviado:?"#,                // Apple Mail (es)
        #"-{2,}\s*weitergeleitete nachricht\s*-{2,}"#,     // Gmail (de)
        #"-{2,}\s*message transféré\s*-{2,}"#,             // Gmail (fr)
        #"-{2,}\s*mensaje reenviado\s*-{2,}"#,             // Gmail (es)
    ]

    /// Whole-line form: `^\s*(marker)\s*$`.
    private static let forwardMarkerLinePatterns: [NSRegularExpression] = compileCruft(forwardMarkerBodies)

    /// Prefix form: `^\s*(marker)` — the marker leads, content follows.
    private static let forwardMarkerPrefixPatterns: [NSRegularExpression] = forwardMarkerBodies.compactMap {
        try? NSRegularExpression(pattern: "^\\s*(\($0))", options: [.caseInsensitive])
    }

    /// Test pin: a line that IS a forward marker (whole-line form).
    static func isForwardMarkerLine(_ line: String) -> Bool {
        matchesAny(line, forwardMarkerLinePatterns)
    }

    /// Test pin: text that BEGINS with a forward marker (prefix form).
    static func startsWithForwardMarker(_ text: String) -> Bool {
        matchesAny(String(text.prefix(200)), forwardMarkerPrefixPatterns)
    }

    /// The From / Date / Subject a forward's attribution block yields, when it
    /// yields anything. `isParseable` gates the card's mini-header (spec E2:
    /// mini-header when parseable, plain labeled inset otherwise).
    struct ForwardAttribution: Equatable {
        var from: String? = nil
        var date: String? = nil
        var subject: String? = nil
        var isParseable: Bool { from != nil }
    }

    /// Parse From/Date/Subject out of a forward attribution block. Works on
    /// both collapsed element text ("From: A Date: B Subject: C To: D") and
    /// multi-line plaintext headers. Values cap at 150 chars — an uncapped
    /// match with no following header token would swallow the body.
    static func parseForwardAttribution(in text: String) -> ForwardAttribution {
        let head = String(text.prefix(600))
        let range = NSRange(head.startIndex..., in: head)
        func field(_ names: [String]) -> String? {
            for name in names {
                let pattern = "(?:^|\\s)\(name)\\s*:\\s*(.{1,150}?)\\s*(?=\\s(?:from|sent|date|subject|to|cc|reply-to)\\s*:|\\n|$)"
                guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                      let m = re.firstMatch(in: head, range: range),
                      let r = Range(m.range(at: 1), in: head) else { continue }
                let v = head[r].trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { return v }
            }
            return nil
        }
        return ForwardAttribution(from: field(["from"]),
                                  date: field(["date", "sent"]),
                                  subject: field(["subject"]))
    }

    // MARK: - Display-wrapper constants (E1/E2/E3)

    /// Wrapper/card class names + labels — pinned by tests and reader.css,
    /// shared with ReaderHTML's plaintext/rfc822 card assembly.
    static let quoteWrapperClass = "vireo-quote"
    static let forwardCardClass = "vireo-forward-card"
    static let quoteSummaryLabel = "Show quoted message"
    /// The open-state label. Both labels live in the summary as class-tagged
    /// divs; reader.css shows exactly one per state (content JS is disabled,
    /// so the flip must be pure CSS).
    static let quoteSummaryOpenLabel = "Hide quoted message"
    static let quoteShowLabelClass = "vireo-quote-show"
    static let quoteHideLabelClass = "vireo-quote-hide"
    static let forwardCardLabel = "Forwarded message"
    /// The card's "open alone in a window" link — shared by inline cards
    /// (`pmfwd:` + card index) and .eml cards (`pmembed:` + part id).
    static let forwardOpenLinkClass = "vireo-forward-open"
    static let forwardOpenLinkLabel = "Open in New Window"

    /// E3 — when the visible remainder is thinner than this, the collapsed
    /// portion is suspected of BEING the message… The bar is deliberately
    /// near-zero: a short reply riding a long quoted chain ("No worries —
    /// thanks!") is the single most common shape of business email and the
    /// exact case the chip exists for. 200 force-opened nearly all of them
    /// (0.0.70 field find); only a survivor with essentially no prose ("FYI",
    /// "See below.") means the quote is the message.
    static let quoteGuardMinSurvivorChars = 30
    /// …and a collapsed portion more than this many times the survivor (or one
    /// carrying an image) renders pre-expanded.
    static let quoteGuardDominanceRatio = 2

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
        // Surviving tables are DATA tables (flattenLayoutTables already
        // unwrapped scaffolding) — a report table (numeric columns + one wide
        // text column) needs its own horizontal-scroll lane instead of being
        // crushed to the reading column's width (design review, 0.0.76).
        // reader.css keys off `.vireo-table-scroll`.
        try wrapTablesForScroll(in: doc)
    }

    /// Wrap each surviving `<table>` in `<div class="vireo-table-scroll">` so
    /// reader.css can give it its own `overflow-x: auto` lane, independent of
    /// the page's own horizontal-scroll backstop. Skips a table that already
    /// lost its parent (defensive — nothing currently removes a table after
    /// `flattenLayoutTables` runs, but a future pass reorder shouldn't crash).
    private static func wrapTablesForScroll(in doc: Document) throws {
        for table in try doc.select("table").array() {
            guard table.parent() != nil else { continue }
            let wrapper = Element(try Tag.valueOf("div"), "")
            try wrapper.addClass("vireo-table-scroll")
            try table.before(wrapper)
            try table.remove()
            try wrapper.appendChild(table)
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

    /// Reads the size/alt/link-context `BlockedImagePlaceholder.decide` needs
    /// off a blocked `<img>` — width/height from either the attribute or an
    /// inline style (senders write both), plus whether it's the sole content
    /// of its parent link (the social-icon-footer pattern).
    private static func blockedImageInfo(for img: Element) -> BlockedImagePlaceholder.ImageInfo {
        let style = try? img.attr("style")
        let width = BlockedImagePlaceholder.declaredPixels(
            attr: try? img.attr("width"), style: style, property: "width")
        let height = BlockedImagePlaceholder.declaredPixels(
            attr: try? img.attr("height"), style: style, property: "height")
        let alt = try? img.attr("alt")
        var isSoleLinkContent = false
        if let parent = img.parent(), parent.tagName() == "a" {
            let otherText = ((try? parent.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let siblingImages = ((try? parent.select("img").array().count) ?? 1)
            isSoleLinkContent = otherText.isEmpty && siblingImages == 1
        }
        return BlockedImagePlaceholder.ImageInfo(width: width, height: height, alt: alt,
                                                  isSoleLinkContent: isSoleLinkContent)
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

    /// E1 — collapse, never delete. Quote containers wrap in a
    /// `<details class="vireo-quote">` disclosure (content one click away,
    /// JS-free); containers the classifier calls FORWARDS render as a visible
    /// labeled card instead (E2 — a forward's payload IS the message).
    /// Display path only: `plainText` (reply quoting) and the compose
    /// pipeline never come through here.
    private static func collapseQuotes(from doc: Document, subjectIsForward: Bool,
                                       subjectIsReply: Bool = false) throws {
        // MUST run before the container pass: it decides whether to wrap by
        // looking at what follows the attribution, and that evidence moves
        // once the containers are wrapped.
        try wrapAtUnmarkedAttribution(in: doc)
        let combined = quoteSelectors.joined(separator: ", ")
        // Document-order card counter — becomes each card's pmfwd: index.
        // select() returns document order, and cards land at their
        // container's position, so generation order IS document order.
        var forwardCardIndex = 0
        for el in try doc.select(combined).array() {
            guard el.parent() != nil else { continue }
            // Nested containers travel with their outer wrapper — one outer
            // card/chip, inner content untouched.
            guard !isInsideDisplayWrapper(el) else { continue }
            if isForwardContainer(el, subjectIsForward: subjectIsForward,
                                  subjectIsReply: subjectIsReply) {
                try renderForwardCard(around: el, openIndex: forwardCardIndex)
                forwardCardIndex += 1
            } else if el.tagName() == "div", el.id().lowercased().hasPrefix("divrplyfwdmsg") {
                // Outlook's container is the quoted HEADER only — the quoted
                // body follows as siblings, so the chip must absorb them too
                // (a header-only fold would leave the whole chain visible).
                // Outlook's own <hr> separator above the header goes with it:
                // the chip draws its own rule.
                if let prev = try? el.previousElementSibling(), prev.tagName() == "hr" {
                    try prev.remove()
                }
                try wrapSelfAndFollowing(el)
            } else {
                try wrapInQuoteDisclosure(el)
            }
        }
        // Some clients (Postbox, Apple Mail) put the "On … wrote:" attribution — or
        // a mobile signature — in a sibling element, NOT inside the blockquote.
        // Remove any element that is JUST one of those cruft lines (the chip
        // stands in for the attribution). The media guard mirrors
        // removeTrailingBlanks: `el.text()` can't see an <img>, so a "Sent
        // from my iPhone" div CARRYING the photo used to take the photo with
        // it (2026-08-03 image audit). Content already inside a wrapper is
        // the preserved quote — leave every line of it alone.
        for el in try doc.select("div, p, span").array() {
            let text = ((try? el.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count < 160 else { continue }
            guard !isInsideDisplayWrapper(el) else { continue }
            let noMedia = ((try? el.select("img, hr, table").array().isEmpty) ?? true)
            if isCruftLine(text), noMedia { try? el.remove() }
        }
        // AFTER cruft removal — a removed attribution/signature line between
        // two wrappers is exactly what makes them adjacent.
        try mergeAdjacentQuoteWrappers(in: doc)
        try removeTrailingBlanks(from: doc)
    }

    /// 0.0.73 — one chip per run: clients that emit several quote fragments
    /// used to stack a chip per fragment. iPhone Mail is the worst offender —
    /// the attribution rides in its OWN `<blockquote type=cite>` nested a div
    /// deeper than the body blockquote, so adjacency is by DOCUMENT ORDER,
    /// not siblinghood (`nextQuoteWrapper` climbs and descends the same way
    /// `previousContent` does). Wrappers with nothing visible between them
    /// merge into the first; content is moved, never deleted.
    private static func mergeAdjacentQuoteWrappers(in doc: Document) throws {
        for wrapper in try doc.select("details.\(quoteWrapperClass)").array() {
            guard wrapper.parent() != nil else { continue }   // already merged away
            while let next = nextQuoteWrapper(after: wrapper) {
                for n in Array(next.getChildNodes()) {
                    if let e = n as? Element, e.tagName() == "summary" { continue }
                    try n.remove()
                    try wrapper.appendChild(n)
                }
                try next.remove()
            }
        }
    }

    /// The next collapse wrapper after `el` in document order, when only
    /// blank text, `<br>`s, and empty spacer elements separate them —
    /// forward mirror of `previousContent`, plus one descent: a sibling
    /// that is just a wrapper in a shell (`<div><details…></details></div>`)
    /// yields its inner wrapper. Real content between wrappers returns nil —
    /// merging across it would move it into the wrong place.
    private static func nextQuoteWrapper(after el: Element) -> Element? {
        var node: Node = el
        while true {
            if let sib = node.nextSibling() {
                node = sib
            } else if let parent = node.parent(), parent.nodeName() != "#root",
                      parent.nodeName() != "body" {
                node = parent
                continue   // re-loop to take the parent's next sibling, not the parent itself
            } else {
                return nil
            }
            if let t = node as? TextNode {
                if t.text().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                return nil
            }
            guard let e = node as? Element else { continue }
            if e.tagName() == "br" { continue }
            if e.tagName() == "details", e.hasClass(quoteWrapperClass) { return e }
            let text = ((try? e.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let media = (try? e.select("img, hr, table").array().count) ?? 0
            if text.isEmpty, media == 0 { continue }   // empty spacer element
            // A shell holding ONLY a wrapper (all its visible text and media
            // are the wrapper's own) — descend to that wrapper.
            if let inner = try? e.select("details.\(quoteWrapperClass)").first() {
                let innerText = ((try? inner.text()) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let innerMedia = (try? inner.select("img, hr, table").array().count) ?? 0
                if text == innerText, media == innerMedia { return inner }
            }
            return nil   // real content — never merge across it
        }
    }

    /// Whether `el` already lives inside a collapse wrapper or forward card.
    private static func isInsideDisplayWrapper(_ el: Element) -> Bool {
        el.parents().contains {
            ($0.tagName() == "details" && $0.hasClass(quoteWrapperClass))
                || ($0.tagName() == "div" && $0.hasClass(forwardCardClass))
        }
    }

    /// E2 — classify a quote container: any one signal makes it a forward.
    static func isForwardContainer(_ el: Element, subjectIsForward: Bool,
                                   subjectIsReply: Bool = false) -> Bool {
        if subjectIsForward { return true }
        // Outlook wraps the quoted header of replies AND forwards in this
        // same div (it is literally named "RplyFwd") — on its own it proves
        // nothing. A Re: subject means reply quoting: collapse chip, not a
        // card (0.0.71 field find — every Outlook reply in a Re: thread
        // rendered as a fully-visible "Forwarded message" card). The
        // explicit dashed/`Begin forwarded` markers below are unambiguous
        // and stay trusted regardless of subject.
        if el.tagName() == "div", el.id().lowercased().hasPrefix("divrplyfwdmsg") {
            return !subjectIsReply
        }
        let text = ((try? el.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if startsWithForwardMarker(text) { return true }
        if let prevText = precedingContentText(before: el), isForwardMarkerLine(prevText) { return true }
        return false
    }

    /// Trimmed text of the nearest preceding content (sibling-then-ancestor
    /// walk, mirror of `nextContent`), when it is short enough to be a marker
    /// line rather than body prose. nil = nothing (or nothing marker-sized).
    private static func precedingContentText(before el: Element) -> String? {
        guard let node = previousContent(before: el) else { return nil }
        let text: String
        if let t = node as? TextNode {
            text = t.text().trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let e = node as? Element {
            text = ((try? e.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            return nil
        }
        guard !text.isEmpty, text.count < 160 else { return nil }
        return text
    }

    /// The previous node with visible content before `el` in document order
    /// (preceding siblings, climbing out of exhausted ancestors). Skips blank
    /// text, `<br>`s, and empty blocks.
    private static func previousContent(before el: Element) -> Node? {
        var node: Node = el
        while true {
            if let sib = node.previousSibling() {
                node = sib
            } else if let parent = node.parent(), parent.nodeName() != "#root", parent.nodeName() != "body" {
                node = parent
                continue   // re-loop to take the parent's previous sibling, not the parent itself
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

    /// Wrap one quote container in the `<details>` disclosure chip.
    private static func wrapInQuoteDisclosure(_ el: Element) throws {
        let details = try newQuoteDisclosure()
        try el.before(details)
        try el.remove()
        try details.appendChild(el)
    }

    private static func newQuoteDisclosure() throws -> Element {
        let details = Element(try Tag.valueOf("details"), "")
        try details.addClass(quoteWrapperClass)
        let summary = try details.appendElement("summary")
        // Both state labels ride along as divs (div+class survives the clean
        // allowlist); reader.css displays one per open state.
        let show = try summary.appendElement("div")
        try show.addClass(quoteShowLabelClass)
        try show.text(quoteSummaryLabel)
        let hide = try summary.appendElement("div")
        try hide.addClass(quoteHideLabelClass)
        try hide.text(quoteSummaryOpenLabel)
        return details
    }

    /// E2 — replace a forward container's position with an inset labeled card
    /// holding it: "Forwarded message" label, a From/Date/Subject mini-header
    /// when the attribution block parses, the container's own content as the
    /// card body. A marker-only line immediately before the container is
    /// absorbed — the label replaces it.
    private static func renderForwardCard(around el: Element, openIndex: Int) throws {
        if let prev = previousContent(before: el) as? Element,
           let prevText = precedingContentText(before: el),
           isForwardMarkerLine(prevText),
           ((try? prev.select("img, hr, table").array().isEmpty) ?? true) {
            try prev.remove()
        }
        let card = Element(try Tag.valueOf("div"), "")
        try card.addClass(forwardCardClass)
        let label = try card.appendElement("div")
        try label.addClass("vireo-forward-label")
        try label.text(forwardCardLabel)
        // The card's escape hatch: `pmfwd:<index>` opens THIS card alone in
        // a window (the index is document order — the window re-builds the
        // carrier's reader HTML and extracts the same card). The link and
        // its class survive clean() via the a-tag whitelist entries.
        let open = try card.appendElement("a")
        try open.addClass(forwardOpenLinkClass)
        try open.attr("href", "pmfwd:\(openIndex)")
        try open.text(forwardOpenLinkLabel)
        let attribution = parseForwardAttribution(in: (try? el.text()) ?? "")
        if attribution.isParseable {
            let meta = try card.appendElement("div")
            try meta.addClass("vireo-forward-meta")
            for (name, value) in [("From", attribution.from), ("Date", attribution.date),
                                  ("Subject", attribution.subject)] {
                guard let value else { continue }
                let row = try meta.appendElement("div")
                try row.addClass("vireo-forward-meta-row")
                try row.text("\(name): \(value)")
            }
        }
        let body = try card.appendElement("div")
        try body.addClass("vireo-forward-body")
        try el.before(card)
        try el.remove()
        try body.appendChild(el)
    }

    /// The INNER content of the `index`-th forward card (document order) in
    /// BUILT reader HTML — the inline-forward window's page. The window
    /// re-runs the same build the reader used, so indexes and rendering
    /// match exactly; the card chrome (label, open link) is stripped because
    /// the window's title bar and existence play those roles. nil when the
    /// html holds no such card (e.g. a sender-authored pmfwd link with a
    /// bogus index) — the caller shows its honest empty state.
    static func forwardCardContent(inBuiltHTML html: String, at index: Int) -> String? {
        #if canImport(SwiftSoup)
        return HTMLGate.locked {
            guard let doc = try? SwiftSoup.parse(html),
                  let cards = try? doc.select("div.\(forwardCardClass)").array(),
                  cards.indices.contains(index) else { return nil }
            let card = cards[index]
            try? card.select("div.vireo-forward-label").remove()
            try? card.select("a.\(forwardOpenLinkClass)").remove()
            return try? card.html()
        }
        #else
        return nil
        #endif
    }

    // MARK: E3 — proportionality guard

    /// A message that is almost entirely "quote" IS the message: when the
    /// surviving visible text is short and a collapsed chip dominates it (or
    /// hides an image), emit that chip pre-expanded (`open`).
    static func applyQuoteProportionality(in doc: Document) throws {
        let wrappers = try doc.select("details.\(quoteWrapperClass)").array()
        guard !wrappers.isEmpty else { return }
        let bodyText = ((try? doc.body()?.text()) ?? "")
        var collapsedTotal = 0
        var measured: [(el: Element, collapsed: Int, hasImage: Bool)] = []
        for d in wrappers {
            let text = ((try? d.text()) ?? "")
            // The chip's own chrome (both state labels) isn't quoted content.
            let chrome = d.children().array().first(where: { $0.tagName() == "summary" })
                .flatMap { try? $0.text() } ?? ""
            let collapsed = max(0, text.count - chrome.count)
            let hasImage = ((try? d.select("img").array().isEmpty) == false)
            measured.append((d, collapsed, hasImage))
            collapsedTotal += text.count
        }
        let survivor = max(0, bodyText.count - collapsedTotal)
        guard survivor < quoteGuardMinSurvivorChars else { return }
        for m in measured where m.collapsed > survivor * quoteGuardDominanceRatio || m.hasImage {
            try m.el.attr("open", "")
        }
    }

    /// iPhone Mail sometimes pastes the quoted message as bare `<div>`s after
    /// the "On … wrote:" attribution, with NO quote container the selectors can
    /// catch (field find 2026-07-16: Matt's own reply fully visible in the
    /// thread view). When the attribution's next content is NOT a marked quote
    /// container, everything after it IS the quote — wrap it all in the
    /// disclosure chip. When a marked container follows, leave it to the
    /// container pass: that protects bottom-posted replies, where real content
    /// follows the blockquote.
    private static func wrapAtUnmarkedAttribution(in doc: Document) throws {
        let containers = quoteSelectors.joined(separator: ", ")
        for el in try doc.select("div, p, span").array() {
            let text = ((try? el.text()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count < 160, matchesAny(text, attributionPatterns) else { continue }
            // Inside a marked container (e.g. Gmail's attribution div lives in
            // .gmail_quote) → the container pass wraps the whole thing.
            if el.parents().contains(where: { (try? $0.iS(containers)) == true }) { return }
            guard let next = nextContent(after: el) else { return }
            if let nextEl = next as? Element, (try? nextEl.iS(containers)) == true { return }
            // Refuse to wrap ACROSS an image: this pass is a heuristic for
            // unmarked bare-div quotes, and a misfire that hides a photo is
            // worse than a visible quote (2026-08-03 image audit). Marked
            // containers still collapse normally via the container pass.
            if followingContainsImage(el) { return }
            try wrapSelfAndFollowing(el)
            return
        }
    }

    /// Move `el` and everything after it in document order (its following
    /// siblings, then each ancestor's following siblings, up to `<body>`) into
    /// one disclosure chip inserted at `el`'s position.
    private static func wrapSelfAndFollowing(_ el: Element) throws {
        var toMove: [Node] = []
        var node: Node? = el
        while let n = node, n.nodeName() != "body", n.nodeName() != "#root" {
            var sib = n.nextSibling()
            while let s = sib { toMove.append(s); sib = s.nextSibling() }
            node = n.parent()
        }
        let details = try newQuoteDisclosure()
        try el.before(details)
        try el.remove()
        try details.appendChild(el)
        for n in toMove {
            try n.remove()
            try details.appendChild(n)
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

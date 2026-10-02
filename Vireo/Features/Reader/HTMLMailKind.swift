import Foundation

/// What kind of HTML a message body is, for choosing the view it OPENS in
/// (`ReaderOpenMode.automatic`):
///
/// - `.textLike` — personal mail written in a mail client (Gmail, Apple
///   Mail, Outlook): divs, paragraphs, line breaks and quote blocks, at most
///   a trivial table. It opens in Reader: our measure, type and dark mode.
/// - `.designed` — newsletters, receipts, notifications: layout tables,
///   coloured canvases, media queries, ESP template markup. It opens in
///   Original, the sender's HTML untouched.
///
/// Pure and cheap: regular-expression probes over (a capped prefix of) the
/// raw body — no DOM parse, so it can run before every thread open. When
/// unsure it answers `.designed`: leaving a designed email untouched is the
/// safer failure (forcing the reading view on one flattens it).
enum HTMLMailKind: String, Equatable {
    case textLike
    case designed

    // MARK: - Thresholds

    /// A `<table>` at least this wide (width attribute or inline px width)
    /// is a layout table — the 600px email column and its cousins.
    static let wideTableMinWidth = 480
    /// Table cells/tables painted a non-white colour. One can be a
    /// signature's accent; two or more is a designed layout.
    static let backgroundCellThreshold = 2
    /// `width=` attributes on table/td/th — a fixed-grid layout. (`<col>`
    /// is excluded: a spreadsheet pasted into a reply carries those.)
    static let layoutWidthAttributeThreshold = 6
    /// Nested/stacked tables beyond a signature's worth.
    static let layoutTableThreshold = 4
    /// With no positive personal-client marker, more tables than this
    /// is "unsure" — and unsure leans designed.
    static let trivialTableCount = 1
    /// Only this many UTF-16 units are scanned. Every designed signal lives
    /// in the head or the first screenful of markup; the cap bounds the cost
    /// on a body carrying multi-megabyte inline data.
    static let maxScannedLength = 400_000

    // MARK: - Signals

    /// The evidence, kept as data so tests (and logs) can say WHY.
    struct Signals: Equatable, CustomStringConvertible {
        /// `<!--[if mso]>`-style conditional comments (ignored for
        /// Outlook-authored personal mail, whose head carries them too).
        var msoConditional = false
        /// Email-service-provider template markup: Mailchimp/Klaviyo/
        /// HubSpot/Constant Contact/myenotice/Substack/MJML classes or ids,
        /// `x-apple-data-detectors` resets, `mc:edit`, ESP-hosted images.
        var espMarker = false
        /// `@media` inside a `<style>` block (responsive template).
        var mediaQuery = false
        /// A `<center>` wrapper.
        var centerWrapper = false
        /// A non-white background on `<body>` (attribute, inline style, or a
        /// `body`/`html` rule in a `<style>` block).
        var bodyBackground = false
        /// A non-white background on the document's first container.
        var outerContainerBackground = false
        var wideLayoutTables = 0
        var backgroundCells = 0
        var layoutWidthAttributes = 0
        var tableCount = 0
        /// gmail_quote / AppleMailSignature / WordSection1 / elementToProof /
        /// `<blockquote type="cite">` … — written in a personal mail client.
        var personalClientMarker = false
        /// Word-generated HTML (desktop Outlook).
        var outlookAuthored = false

        /// The designed signals that fired, by name. Empty = none.
        var designedReasons: [String] {
            var out: [String] = []
            if msoConditional { out.append("mso-conditional") }
            if espMarker { out.append("esp-marker") }
            if mediaQuery { out.append("media-query") }
            if centerWrapper { out.append("center") }
            if bodyBackground { out.append("body-background") }
            if outerContainerBackground { out.append("outer-background") }
            if wideLayoutTables > 0 { out.append("wide-table") }
            if backgroundCells >= HTMLMailKind.backgroundCellThreshold { out.append("background-cells") }
            if layoutWidthAttributes >= HTMLMailKind.layoutWidthAttributeThreshold { out.append("width-attributes") }
            if tableCount >= HTMLMailKind.layoutTableThreshold { out.append("tables") }
            return out
        }

        var description: String {
            "designed=[\(designedReasons.joined(separator: ","))] tables=\(tableCount) "
                + "personal=\(personalClientMarker) outlook=\(outlookAuthored)"
        }
    }

    // MARK: - Classification

    static func classify(isHTML: Bool, body: String) -> HTMLMailKind {
        isHTML ? classify(html: body) : .textLike   // plain text is the most text-like there is
    }

    static func classify(_ message: ParsedMessage) -> HTMLMailKind {
        classify(isHTML: message.isHTML, body: message.body)
    }

    static func classify(html: String) -> HTMLMailKind {
        verdict(for: signals(in: html))
    }

    /// Any designed signal → designed. Otherwise text-like only on positive
    /// evidence — a personal-client marker, or structure too simple to be a
    /// layout (at most a trivial table). Everything else is unsure → designed.
    static func verdict(for s: Signals) -> HTMLMailKind {
        guard s.designedReasons.isEmpty else { return .designed }
        if s.personalClientMarker || s.tableCount <= trivialTableCount { return .textLike }
        return .designed
    }

    static func signals(in html: String) -> Signals {
        let doc = html.utf16.count > maxScannedLength
            ? (html as NSString).substring(to: maxScannedLength) : html
        let styles = Pattern.styleBlock.matches(in: doc).map { $0.group(1, in: doc) }.joined(separator: "\n")

        var s = Signals()
        s.outlookAuthored = Pattern.outlookAuthored.found(in: doc)
        s.personalClientMarker = s.outlookAuthored || Pattern.personalClient.found(in: doc)
        s.msoConditional = Pattern.msoConditional.found(in: doc) && !s.outlookAuthored
        s.espMarker = Pattern.espClassOrID.found(in: doc) || Pattern.espLiteral.found(in: doc)
            || Pattern.espImage.found(in: doc)
        s.mediaQuery = styles.range(of: "@media", options: .caseInsensitive) != nil
        s.centerWrapper = Pattern.center.found(in: doc)
        s.bodyBackground = Pattern.bodyTag.matches(in: doc).contains { hasColouredBackground(tag: $0.group(0, in: doc)) }
            || Pattern.rootStyleRule.matches(in: styles).contains {
                hasColouredBackground(declarations: $0.group(1, in: styles))
            }
        if let first = Pattern.firstContainer.firstMatch(in: doc) {
            s.outerContainerBackground = hasColouredBackground(tag: first.group(0, in: doc))
        }
        let tables = Pattern.tableTag.matches(in: doc).map { $0.group(0, in: doc) }
        s.tableCount = tables.count
        s.wideLayoutTables = tables.filter { (declaredWidth(ofTag: $0) ?? 0) >= wideTableMinWidth }.count
        s.backgroundCells = Pattern.cellTag.matches(in: doc)
            .filter { hasColouredBackground(tag: $0.group(0, in: doc)) }.count
        s.layoutWidthAttributes = Pattern.cellWidthAttribute.matches(in: doc).count
        return s
    }

    // MARK: - Helpers

    /// The px width a table tag declares — `width="600"` (not a percentage)
    /// or an inline `width: 600px`.
    static func declaredWidth(ofTag tag: String) -> Int? {
        for pattern in [Pattern.widthAttribute, Pattern.widthStyle] {
            if let m = pattern.firstMatch(in: tag), let n = Int(m.group(1, in: tag)) { return n }
        }
        return nil
    }

    /// Does an element's start tag paint a non-white background? Covers
    /// `bgcolor=`, the legacy `background=` image attribute, and
    /// `background`/`background-color` in its inline style.
    static func hasColouredBackground(tag: String) -> Bool {
        if Pattern.backgroundImageAttribute.found(in: tag) { return true }
        if let m = Pattern.bgcolorAttribute.firstMatch(in: tag), !isPlainBackground(m.group(1, in: tag)) { return true }
        if let m = Pattern.styleAttribute.firstMatch(in: tag) {
            return hasColouredBackground(declarations: m.group(1, in: tag))
        }
        return false
    }

    /// Does a CSS declaration list paint a non-white background?
    static func hasColouredBackground(declarations: String) -> Bool {
        Pattern.backgroundDeclaration.matches(in: declarations)
            .contains { !isPlainBackground($0.group(1, in: declarations)) }
    }

    /// White, transparent, or nothing — the backgrounds personal mail
    /// clients paint (new Outlook sets `background-color: white` on every
    /// paragraph) and that read the same as our own white canvas.
    static func isPlainBackground(_ raw: String) -> Bool {
        let v = raw.lowercased()
            .replacingOccurrences(of: "!important", with: "")
            .replacingOccurrences(of: " ", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"';"))
        return Self.plainBackgrounds.contains(v)
    }

    private static let plainBackgrounds: Set<String> = [
        "", "none", "transparent", "inherit", "initial", "unset", "white",
        "#fff", "#ffffff", "#ffff", "#ffffffff",
        "rgb(255,255,255)", "rgba(255,255,255,1)", "rgba(0,0,0,0)",
    ]

    /// Compiled once — the probes run on every thread open.
    private enum Pattern {
        static let styleBlock = rx(#"<style\b[^>]*>(.*?)</style>"#, dotAll: true)
        static let outlookAuthored = rx(#"WordSection1|class\s*=\s*["']?MsoNormal"#)
        static let personalClient = rx(
            #"gmail_quote|gmail_attr|gmail_signature|gmail_default|AppleMailSignature|lineBreakAtBeginningOf"#
            + #"|-webkit-nbsp-mode|<blockquote[^>]*\btype\s*=\s*["']?cite|elementToProof|divRplyFwdMsg"#
            + #"|moz-cite-prefix|moz-signature|yahoo_quoted"#)
        static let msoConditional = rx(#"<!--\[if[^\]]*mso"#)
        /// A class/id TOKEN that starts with an ESP's template prefix.
        static let espClassOrID = rx(
            #"\b(?:class|id)\s*=\s*["']?(?:[^"'>]*\s)?"#
            + #"(?:mcn|templateContainer|bodyTable|klaviyo|kl-|hs_|hse-|hubspot|ctct|constantcontact"#
            + #"|myenotice|pencraft|pc-reset|esd-|es-wrapper|mj-|mailerlite)"#)
        static let espLiteral = rx(#"x-apple-data-detectors|\bmc:edit\b"#)
        /// Images served from an ESP's own hosts (a LINK to one is not a
        /// marker — people link to Substack posts in personal mail).
        static let espImage = rx(
            #"<img\b[^>]*\bsrc\s*=\s*["']?https?://[^"'>\s]*"#
            + #"(?:list-manage\.com|mcusercontent\.com|klaviyo|hubspot|hs-sites|constantcontact|ctctcdn"#
            + #"|myenotice\.com|substackcdn\.com|sendgrid\.net|mailchimp)"#)
        static let center = rx(#"<center\b"#)
        static let bodyTag = rx(#"<body\b[^>]*>"#)
        static let rootStyleRule = rx(#"(?:^|[\s,}])(?:body|html)\b[^{}]*\{([^}]*)\}"#)
        static let firstContainer = rx(#"<(?:table|div|center)\b[^>]*>"#)
        static let tableTag = rx(#"<table\b[^>]*>"#)
        static let cellTag = rx(#"<(?:table|td|th)\b[^>]*>"#)
        static let cellWidthAttribute = rx(#"<(?:table|td|th)\b[^>]*\swidth\s*="#)
        static let widthAttribute = rx(#"\bwidth\s*=\s*["']?(\d+)(?![\d%])"#)
        static let widthStyle = rx(#"(?:^|[\s;"'])width\s*:\s*(\d+)px"#)
        static let backgroundImageAttribute = rx(#"\sbackground\s*="#)
        static let bgcolorAttribute = rx(#"\bbgcolor\s*=\s*["']?([^"'\s>]*)"#)
        static let styleAttribute = rx(#"\bstyle\s*=\s*(?:"([^"]*)"|'([^']*)')"#)
        static let backgroundDeclaration = rx(#"(?:^|[\s;])background(?:-color)?\s*:\s*([^;]*)"#)

        static func rx(_ pattern: String, dotAll: Bool = false) -> NSRegularExpression {
            var options: NSRegularExpression.Options = [.caseInsensitive]
            if dotAll { options.insert(.dotMatchesLineSeparators) }
            // Literal, test-pinned patterns — a failure here is a programmer error.
            return try! NSRegularExpression(pattern: pattern, options: options)
        }
    }
}

private extension NSRegularExpression {
    func found(in s: String) -> Bool { firstMatch(in: s) != nil }
    func firstMatch(in s: String) -> NSTextCheckingResult? {
        firstMatch(in: s, range: NSRange(s.startIndex..., in: s))
    }
    func matches(in s: String) -> [NSTextCheckingResult] {
        matches(in: s, range: NSRange(s.startIndex..., in: s))
    }
}

private extension NSTextCheckingResult {
    /// Capture group `i`'s text ("" when it didn't participate). For the
    /// style attribute's two alternatives, group 1 falls back to group 2.
    func group(_ i: Int, in s: String) -> String {
        for index in (i == 1 ? [1, 2] : [i]) where index < numberOfRanges {
            if let r = Range(range(at: index), in: s) { return String(s[r]) }
        }
        return ""
    }
}

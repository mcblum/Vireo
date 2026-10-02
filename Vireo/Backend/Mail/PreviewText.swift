import Foundation

/// What a message-list preview line shows: THIS message's own contribution,
/// never the quoted history underneath it.
///
/// Field report 2026-10-02: every expanded child row of a 10-message thread
/// ended in the attribution of the message it answered — "…See you soon On
/// Fri, Oct 2, 2026 at 8:52 AM Matt Blum <matt@mattblum.com> wrote:". Two
/// shapes of text reach the preview, so there are two passes:
///
/// - `ownContribution` — LINE-based, for a body still in hand with its line
///   breaks (`SnippetStore.note`, the reader/thread-preview backfill). Drops
///   `>` lines and cuts at the first attribution / reply-header block.
/// - `stripFlattened` — for text whose whitespace is already collapsed (every
///   stored snippet, the fetch path's cleaned body). Cuts at the first
///   attribution or header block found inline.
///
/// `stripQuoteMarkup` is the HTML pre-pass (before flattening): quote
/// containers that clients mark explicitly are removed outright.
///
/// Every pass falls back to its input when stripping would leave nothing — a
/// bare forward or a pure quote still previews as something, never a blank
/// line. Pure and thread-safe (SnippetStore calls it off-main); pinned by
/// PreviewTextTests.
enum PreviewText {

    // MARK: - Line-based

    static func ownContribution(_ text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var kept: [String] = []
        for i in lines.indices {
            if startsQuotedHistory(lines, at: i) { break }
            if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") { continue }
            kept.append(lines[i])
        }
        let own = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return own.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : own
    }

    /// Whole-line attributions, by locale. A line (or a line joined with the
    /// next — Gmail's plain text wraps the attribution at ~76 columns, leaving
    /// "wrote:" alone on the second line) must match one of these entirely.
    private static let attributionLines: [NSRegularExpression] = compile([
        #"^On\s.{4,240}\swrote:$"#,                    // EN (Gmail, Apple Mail, Outlook mobile)
        #"^Le\s.{4,240}\sa\s?écrit\s?:$"#,              // FR
        #"^Am\s.{4,240}\sschrieb.{0,160}:$"#,           // DE
        #"^El\s.{4,240}\sescribió:$"#,                  // ES
        #"^Il\s.{4,240}\sha scritto:$"#,                // IT
        #"^Op\s.{4,240}\sschreef.{0,160}:$"#,           // NL
        #"^Em\s.{4,240}\sescreveu:$"#,                  // PT
        #"^Den\s.{4,240}\sskrev.{0,160}:$"#,            // DA/NO/SV
    ])

    /// Outlook's reply header: "From:" (or a localization) followed within a
    /// few lines by "Sent:"/"Date:". A lone "From: the team, …" sentence has
    /// no Sent: under it and survives.
    private static let headerFrom = compile([#"^\*?(From|De|Von|Van|Da)\s?:\*?\s"#])[0]
    private static let headerSent = compile([#"^\*?(Sent|Date|Envoyé|Gesendet|Verzonden|Inviato|Enviado)\s?:\*?\s"#])[0]
    private static let separator = compile(
        [#"(?i)^-{2,}\s*(Original Message|Ursprüngliche Nachricht|Message d'origine)\s*-{2,}$"#])[0]

    private static func startsQuotedHistory(_ lines: [String], at i: Int) -> Bool {
        let line = lines[i].trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return false }
        if matches(separator, line) { return true }
        // Outlook's "________" rule directly above its header block.
        if line.count >= 10, line.allSatisfy({ $0 == "_" }) {
            return nextNonEmpty(lines, after: i).map { matches(headerFrom, $0) } ?? false
        }
        if matches(headerFrom, line) {
            let window = lines[(i + 1)..<min(lines.count, i + 5)]
            return window.contains { matches(headerSent, $0.trimmingCharacters(in: .whitespaces)) }
        }
        if attributionLines.contains(where: { matches($0, line) }) { return true }
        if i + 1 < lines.count {
            let joined = line + " " + lines[i + 1].trimmingCharacters(in: .whitespaces)
            return attributionLines.contains { matches($0, joined) }
        }
        return false
    }

    private static func nextNonEmpty(_ lines: [String], after i: Int) -> String? {
        guard i + 1 < lines.count else { return nil }
        return lines[(i + 1)...].lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    }

    // MARK: - Flattened

    /// Inline attributions as (lead word, tail). The cut lands on the NEAREST
    /// lead before a tail whose span carries a digit — the date every client
    /// writes. The digit is what keeps prose ("On reflection, the author
    /// wrote: …") intact; "nearest" is what keeps an earlier sentence that
    /// happens to start with "On" from being swallowed.
    private static let inlineAttributions: [(lead: NSRegularExpression, tail: NSRegularExpression)] = [
        ("On", #"\swrote:"#),
        ("Le", #"\sa\s?écrit\s?:"#),
        ("Am", #"\sschrieb\b"#),
        ("El", #"\sescribió:"#),
        ("Il", #"\sha scritto:"#),
        ("Op", #"\sschreef\b"#),
        ("Em", #"\sescreveu:"#),
        ("Den", #"\sskrev\b"#),
    ].map { pair in
        (compile([#"(?<![\p{L}\p{N}])"# + pair.0 + #"\s"#])[0], compile([pair.1])[0])
    }
    /// Longest span between the lead word and the tail (date + name + address).
    private static let maxAttributionSpan = 240

    private static let inlineCuts: [NSRegularExpression] = compile([
        // Outlook header block, flattened: From: … Sent: (or a localized pair).
        #"\*?\b(From|De|Von|Van|Da)\s?:\*?\s.{1,300}?\s\*?(Sent|Date|Envoyé|Gesendet|Verzonden|Inviato|Enviado)\s?:\*?\s"#,
        #"(?i)-{2,}\s*(Original Message|Ursprüngliche Nachricht|Message d'origine)\s*-{2,}"#,
    ])

    static func stripFlattened(_ s: String) -> String {
        let ns = s as NSString
        let full = NSRange(location: 0, length: ns.length)
        var cut = ns.length
        for pair in inlineAttributions {
            if let at = attributionStart(in: ns, lead: pair.lead, tail: pair.tail) { cut = min(cut, at) }
        }
        for re in inlineCuts {
            if let m = re.firstMatch(in: s, range: full) { cut = min(cut, m.range.location) }
        }
        guard cut < ns.length else { return s }
        let head = ns.substring(to: cut)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "_-")))
        return head.isEmpty ? s : head
    }

    private static func attributionStart(in ns: NSString, lead: NSRegularExpression,
                                         tail: NSRegularExpression) -> Int? {
        let s = ns as String
        for t in tail.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let windowStart = max(0, t.range.location - maxAttributionSpan)
            let window = NSRange(location: windowStart, length: t.range.location - windowStart)
            guard let l = lead.matches(in: s, range: window).last else { continue }
            let span = ns.substring(with: NSRange(location: l.range.location,
                                                  length: t.range.location - l.range.location))
            if span.rangeOfCharacter(from: .decimalDigits) != nil { return l.range.location }
        }
        return nil
    }

    // MARK: - HTML pre-pass

    /// Containers that mark everything after them as quoted history — the
    /// HTML is truncated at the first one (each client appends its quote
    /// AFTER the sender's own text and signature).
    private static let quoteContainers: [NSRegularExpression] = compile([
        #"(?i)<div[^>]*class\s*=\s*["'][^"']*\bgmail_quote\b"#,          // Gmail
        #"(?i)<div[^>]*class\s*=\s*["'][^"']*\byahoo_quoted\b"#,         // Yahoo
        #"(?i)<div[^>]*id\s*=\s*["'](divRplyFwdMsg|appendonsend)["']"#,  // Outlook
        #"(?i)<div[^>]*id\s*=\s*["']mail-editor-reference-message-container["']"#,
    ])

    static func stripQuoteMarkup(_ html: String) -> String {
        let ns = html as NSString
        let full = NSRange(location: 0, length: ns.length)
        var cut = ns.length
        for re in quoteContainers {
            if let m = re.firstMatch(in: html, range: full) { cut = min(cut, m.range.location) }
        }
        let head = cut < ns.length ? ns.substring(to: cut) : html
        // Apple Mail / Thunderbird <blockquote type="cite"> — and any other
        // blockquote — is quoted history in a reply.
        return head.replacingOccurrences(of: #"(?is)<blockquote\b[^>]*>.*?</blockquote>"#,
                                         with: " ", options: .regularExpression)
    }

    // MARK: - Helpers

    private static func compile(_ patterns: [String]) -> [NSRegularExpression] {
        // Static patterns: a failure is a programming error caught by the tests.
        patterns.compactMap { try? NSRegularExpression(pattern: $0) }
    }

    private static func matches(_ re: NSRegularExpression, _ s: String) -> Bool {
        re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil
    }
}

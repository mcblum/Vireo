import Foundation

/// "You said you'd attach something, but nothing is attached."
///
/// Scans a draft for language that promises a file — "see attached", "I've
/// enclosed", "here's the PDF" — and reports the phrase that fired. The
/// composer shows a reminder band while the promise is unkept, and Send
/// confirms before it goes out. Both read the SAME predicate, so the banner
/// can never disagree with the dialog.
///
/// **Only the user's own words count.** A reply to a message that said "see
/// attached" must not accuse the sender of forgetting THEIR file, so the
/// quoted history and the prefill furniture (signature, attribution line) are
/// subtracted before matching. Quote blocks are found by the editor's own
/// `.pmBlock == .quote` attribute rather than a `>` convention, so this works
/// on a draft resumed from disk — where `prefillFurniturePlain` is nil —
/// exactly as it does on a fresh reply.
///
/// **Deliberately eager.** The cost of a warning the user waves past is one
/// keystroke; the cost of a miss is the forgotten-attachment follow-up email
/// this exists to prevent. So "attachment" fires even in prose that turns out
/// not to promise a file, and negations ("no attachment needed") are NOT
/// special-cased — "the file is not attached yet" is a true positive, and no
/// cheap rule separates the two.
enum AttachmentIntent {

    /// Cheap pre-filter: the roots every pattern below is built from. A body
    /// containing none of these can't match, so the common draft pays one
    /// substring scan instead of the regex + quote-stripping work. Lowercase —
    /// callers fold case first.
    /// Both apostrophes: macOS substitutes a curly one as the user types.
    private static let roots = ["attach", "enclos", "pfa", "here's", "here\u{2019}s",
                                "here is", "here are", "included", "sending", "sharing"]

    /// Nouns that read as "a file rode along with this email". Used by the
    /// patterns that need a noun to be sure (`here's the …`); the attach/enclose
    /// families are unambiguous on their own.
    private static let fileNoun = """
    (?:file|files|document|documents|doc|docs|pdf|pdfs|photo|photos|picture|pictures|\
    image|images|screenshot|screenshots|screen\\s?shot|spreadsheet|spreadsheets|\
    slide\\s?deck|deck|slides|invoice|invoices|receipt|receipts|resume|résumé|cv|\
    report|reports|contract|contracts|scan|scans|recording|recordings|zip|attachment)
    """

    /// The patterns, most-specific first — the first hit is what the UI quotes
    /// back, so "please find attached" should win over a bare "attached".
    ///
    /// The `attached` guard: "attached to" is usually the ordinary English sense
    /// ("I'm attached to this approach"), so it's excluded — UNLESS it's
    /// attached to this/the email/message/note/thread, which is a file again.
    private static let patterns: [String] = [
        #"\bplease\s+find\s+(?:attached|enclosed)\b"#,
        #"\b(?:attached|enclosed)\s+please\s+find\b"#,
        #"\bpfa\b"#,
        #"\battach(?:ing|ment|ments)\b"#,
        #"\battached\b(?!\s+to\s+(?!(?:this|the)\s+(?:e-?mail|message|note|thread)))"#,
        #"\benclos(?:ed|ing|ure|ures)\b"#,
        #"\bhere(?:'s|’s|\s+is|\s+are)\s+(?:the|my|a|an|your|our|those|these)?\s*"# + fileNoun + #"\b"#,
        #"\b(?:i've|i’ve|i\s+have|i)\s+included\s+(?:the|my|a|an)?\s*"# + fileNoun + #"\b"#,
        #"\b(?:sending|sharing)\s+(?:you\s+)?(?:along\s+)?(?:the|my|a|an)?\s*"# + fileNoun + #"\b"#,
    ]

    /// Compiled once — `NSRegularExpression` construction is the expensive part,
    /// and this runs on every keystroke that survives the pre-filter.
    private static let expressions: [NSRegularExpression] = patterns.compactMap {
        try? NSRegularExpression(pattern: $0, options: .caseInsensitive)
    }

    /// URLs and bare addresses, stripped before matching: a link ending
    /// `/attachment/1234` isn't a promise, and neither is `no-reply@…`.
    private static let noise = try? NSRegularExpression(
        pattern: #"(?:https?://|www\.)\S+|\S+@\S+\.\S+"#, options: .caseInsensitive)

    /// The phrase that promised a file, or nil if nothing did. Case and
    /// spacing come back as the user typed them, so the UI can quote it.
    static func promisedFile(in text: String) -> String? {
        let lowered = text.lowercased()
        guard roots.contains(where: { lowered.contains($0) }) else { return nil }

        let cleaned = noise.map {
            $0.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                        withTemplate: " ")
        } ?? text
        let full = NSRange(cleaned.startIndex..., in: cleaned)
        for expression in expressions {
            guard let match = expression.firstMatch(in: cleaned, range: full),
                  let range = Range(match.range, in: cleaned) else { continue }
            return String(cleaned[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    /// The user's own words: `body` minus its quote blocks, minus any line that
    /// came from the prefill furniture (signature, attribution). Lines rather
    /// than ranges for the furniture pass — the furniture is interleaved with
    /// typed text, and a line the user didn't touch is a line they didn't write.
    static func authoredText(in body: NSAttributedString, furniture: String?) -> String {
        var kept: [String] = []
        let text = body.string as NSString
        body.enumerateAttribute(.pmBlock, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard (value as? String).flatMap(BlockStyle.init) != .quote else { return }
            kept.append(text.substring(with: range))
        }
        let unquoted = kept.joined(separator: "\n")
        guard let furniture, !furniture.isEmpty else { return unquoted }

        let furnitureLines = Set(furniture.components(separatedBy: .newlines).map(Self.normalized))
        return unquoted
            .components(separatedBy: .newlines)
            .filter { !furnitureLines.contains(Self.normalized($0)) }
            .joined(separator: "\n")
    }

    private static func normalized(_ line: String) -> String {
        line.trimmingCharacters(in: .whitespaces)
    }
}

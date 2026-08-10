import Foundation

/// Translates Vireo's friendly search syntax into a raw notmuch query — the layer
/// that makes the search box behave like Datadog/Gmail instead of bare Xapian.
///
/// What it adds on top of notmuch syntax (which still passes through untouched):
///   sunfly                → sunfly*                  bare words prefix-match
///   -word / -from:x       → not …                    exclusion
///   from:*sunflycargo.cn  → from:/[sS]…\.[cC][nN]/   "contains" via notmuch regex
///   subject:r*tes         → subject:/…/              inner wildcards via regex
///   to:*domain.com        → to:"domain.com"          phrase fallback (to/body have no regex)
///   is:unread, has:attachment, is:starred            tag sugar
///   in:trash / in:spam    → (folder:"…/Trash" or … or tag:deleted)  the accounts'
///     trash-/junk-ROLE folder paths OR'd with the tag: folder membership catches
///     externally-deleted mail (no local tag), and naming the tag lifts notmuch's
///     exclude_tags so the results aren't silently empty (in:junk = in:spam)
///   newer:7d / older:1m   → date:7d.. / date:..1m    relative dates
///
/// Semantics notes (learned against a live index, notmuch 0.40):
/// - notmuch regex fields are from/subject/tag/folder/path/mid/thread ONLY; `to:` and
///   `body:` silently degrade to term matching, so wildcards there become phrases.
/// - Regex matching is case-SENSITIVE, so every letter becomes a `[xX]` class.
/// - `$`/`^` anchors behave unpredictably on header fields → everything is unanchored
///   "contains"; a trailing-only `*` stays a native (cheaper) Xapian prefix wildcard.
enum SearchQueryTranslator {

    /// Fields where notmuch supports `field:/regex/`.
    private static let regexFields: Set<String> = ["from", "subject", "tag", "folder", "path", "mid", "thread"]
    /// Fields notmuch knows but can't regex — wildcards degrade to a quoted phrase.
    private static let plainFields: Set<String> = ["to", "body", "date", "id", "attachment", "property", "query", "sexp", "lastmod"]
    /// Bare tokens that are notmuch operators, passed through untouched.
    private static let operators: Set<String> = ["and", "or", "not", "xor", "adj", "near"]

    /// Injected store context the sugar draws on (same pattern for every field):
    /// callers with no store pass nothing and the sugar degrades safely.
    private struct Context {
        let newsletterSenders: [String]
        let trashFolderPaths: [String]
        let junkFolderPaths: [String]
    }

    /// `newsletterSenders`: addresses from the subscriptions store (List-Unsubscribe
    /// senders) — the data behind `is:newsletter`. `trashFolderPaths` /
    /// `junkFolderPaths`: the accounts' trash-/junk-ROLE folder paths (the same
    /// derivation as `QueryBuilder`'s guards) — the data behind `in:trash` /
    /// `in:spam`. Callers with no store pass nothing.
    static func translate(_ input: String, newsletterSenders: [String] = [],
                          trashFolderPaths: [String] = [],
                          junkFolderPaths: [String] = []) -> String {
        let ctx = Context(newsletterSenders: newsletterSenders,
                          trashFolderPaths: trashFolderPaths,
                          junkFolderPaths: junkFolderPaths)
        return tokenize(input).map { translateToken($0, ctx: ctx) }
            .joined(separator: " ")
    }

    // MARK: - Per-token translation

    private static func translateToken(_ token: String, ctx: Context) -> String {
        if operators.contains(token.lowercased()) { return token }

        var t = Substring(token)
        var negated = false
        if t.first == "-", t.count > 1 { negated = true; t = t.dropFirst() }

        // `field:(a OR b)` — expand ourselves: notmuch does NOT distribute a field
        // over a group (`from:(a OR b)` silently matches nothing, verified live).
        if let expanded = expandGroup(String(t), ctx: ctx) {
            return negated ? "not \(expanded)" : expanded
        }
        // Any other parenthesized token is the user writing raw notmuch — hands off.
        if t.contains("(") || t.contains(")") { return token }

        let body = translateBareOrField(String(t), ctx: ctx)
        // Fold `-` against sugar that already carries a `not` (e.g. -is:read → tag:unread).
        if negated {
            return body.hasPrefix("not ") ? String(body.dropFirst(4)) : "not \(body)"
        }
        return body
    }

    /// `from:(a OR b)` / `from:(a, b)` → `(from:a or from:b)`, or nil when the token
    /// isn't a field group. Each element gets the full per-value treatment
    /// (wildcards → regex, aliases), so `from:(*@x.org OR *@y.org)` works too.
    private static func expandGroup(_ t: String, ctx: Context) -> String? {
        guard let colon = t.firstIndex(of: ":"), colon != t.startIndex,
              t[..<colon].allSatisfy({ $0.isLetter }),
              t.index(after: colon) < t.endIndex, t[t.index(after: colon)] == "(",
              t.hasSuffix(")") else { return nil }
        let field = t[..<colon].lowercased()
        let inner = t[t.index(colon, offsetBy: 2)..<t.index(before: t.endIndex)]
        let values = inner
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map(String.init)
            .filter { !["or", "and", "||"].contains($0.lowercased()) }
        guard !values.isEmpty else { return nil }
        let parts = values.map { translateField(field, $0, ctx: ctx) }
        return parts.count == 1 ? parts[0] : "(" + parts.joined(separator: " or ") + ")"
    }

    private static func translateBareOrField(_ t: String, ctx: Context) -> String {
        // A quoted phrase (with no field prefix) passes through untouched.
        if t.first == "\"" { return t }
        // Split "field:value" — only at a colon BEFORE any quote, so "re: hi" isn't a field.
        if let colon = t.firstIndex(of: ":"), colon != t.startIndex,
           t[..<colon].allSatisfy({ $0.isLetter }) {
            let field = t[..<colon].lowercased()
            let value = String(t[t.index(after: colon)...])
            return translateField(field, value, ctx: ctx)
        }
        return translateBareWord(t)
    }

    private static func translateBareWord(_ t: String) -> String {
        guard !t.isEmpty else { return t }
        // Already wildcarded, or contains syntax we shouldn't second-guess → untouched.
        if t.contains("*") || t.contains("\"") || t.contains("/") { return t }
        // Only auto-wildcard word-ish tokens of a useful length; a 1-char prefix
        // expansion is noise, and odd punctuation means the user knows what they want.
        let wordish = t.allSatisfy { $0.isLetter || $0.isNumber || "._@+-'".contains($0) }
        guard wordish, t.count >= 2 else { return t }
        return t + "*"
    }

    private static func translateField(_ field: String, _ value: String,
                                       ctx: Context) -> String {
        // Sugar aliases first.
        switch (field, value.lowercased()) {
        case ("is", "unread"):       return "tag:unread"
        case ("is", "read"):         return "not tag:unread"
        case ("is", "starred"),
             ("is", "flagged"):      return "tag:flagged"
        case ("is", "newsletter"):
            // Backed by the subscriptions store (senders seen with a
            // List-Unsubscribe header). No data yet → match nothing, not everything.
            guard !ctx.newsletterSenders.isEmpty else { return "tag:vireo-impossible" }
            let parts = ctx.newsletterSenders.map { "from:\($0)" }
            return parts.count == 1 ? parts[0] : "(" + parts.joined(separator: " or ") + ")"
        case ("is", "human"):
            // Verdict tags from SenderScreener's pass (Backend/Mail/): no bulk
            // machinery in the headers AND the sender is a real correspondent
            // (emailed / Contacts / trusted). Headers alone can't tell a person
            // from a scammer typing like one — `known` is what makes this mean
            // "an actual person". Parenthesized so `-is:human` negates cleanly.
            return "(tag:screened and not tag:automated and tag:known)"
        case ("is", "stranger"):
            // Human-shaped mail from senders you've never corresponded with —
            // cold outreach and the junk that beat the spam filters.
            return "(tag:screened and not tag:automated and not tag:known)"
        case ("is", "automated"):
            // The machinery verdict (newsletters, notifications, receipts, bounces…).
            return "tag:automated"
        case ("is", let v):          return "tag:\(v)"
        // `in:trash` / `in:spam` — SCOPE to mail that physically lives in the
        // accounts' trash-/junk-ROLE folders. The tag is OR'd in for two
        // reasons: folder membership catches EXTERNALLY-deleted mail (moved to
        // Trash by another client/server rule, so it carries no local
        // `deleted` tag — the resurrection case), and explicitly naming the
        // tag lifts notmuch's `search.exclude_tags` (the documented mention
        // rule — `unexcludedSelector` is the in-repo precedent), so the query
        // isn't a silent, confident zero. No folders known yet → the tag arm
        // alone still finds tagged mail.
        case ("in", "trash"):        return folderScope(ctx.trashFolderPaths, tag: "deleted")
        case ("in", "spam"),
             ("in", "junk"):         return folderScope(ctx.junkFolderPaths, tag: "spam")
        case ("in", let v):          return "tag:\(v)"
        case ("has", "attachment"),
             ("with", "attachment"): return "tag:attachment"
        // `with:trash` / `with:spam` — REVEAL-ONLY: the search keeps its normal
        // scope, but the exclusion-hidden mail is allowed into the results. An
        // always-true clause that names the excluded tag lifts that tag's
        // exclusion without narrowing anything (same trick as
        // `NotmuchClient.unexcludedSelector` / `strandedTrashSelector`) — it
        // survives both exclusion layers, because `NotmuchClient.excluding`
        // and notmuch's own exclude_tags share the mention-opt-in rule.
        case ("with", "trash"):      return "(tag:deleted or not tag:deleted)"
        case ("with", "spam"),
             ("with", "junk"):       return "(tag:spam or not tag:spam)"
        case ("has", let v),
             ("with", let v):        return "tag:\(v)"
        case ("newer", let v),
             ("after", let v):       return "date:\(v).."
        case ("older", let v),
             ("before", let v):      return "date:..\(v)"
        default: break
        }

        // Unknown field ("re:hello") → it wasn't a field at all; search it as a phrase.
        guard regexFields.contains(field) || plainFields.contains(field) else {
            return "\"\(field):\(value)\""
        }

        // Quoted or already-regex values pass through; so does a trailing-only `*`
        // (native Xapian prefix wildcard — cheaper than regex and case-folded).
        let stars = value.filter { $0 == "*" }.count
        let trailingOnly = stars == 1 && value.hasSuffix("*")
        if value.first == "\"" || value.first == "/" || stars == 0 || trailingOnly {
            return "\(field):\(value)"
        }

        // Leading/inner wildcards: regex where notmuch can, phrase where it can't.
        if regexFields.contains(field) {
            return "\(field):\(regexLiteral(value))"
        }
        let stripped = value.replacingOccurrences(of: "*", with: "")
        return "\(field):\"\(stripped)\""
    }

    /// The `in:trash` / `in:spam` scope: the role folders OR'd with the tag.
    /// A single arm (no folders yet) stays bare so `-in:trash` negates cleanly.
    private static func folderScope(_ paths: [String], tag: String) -> String {
        let arms = paths.map { "folder:\"\($0)\"" } + ["tag:\(tag)"]
        return arms.count == 1 ? arms[0] : "(" + arms.joined(separator: " or ") + ")"
    }

    /// A `/…/` notmuch regex for a wildcarded value: `*` → `.*`, letters → `[xX]`
    /// classes (notmuch regex is case-sensitive), everything else escaped literally.
    /// Unanchored on purpose — see the header comment on `$`/`^`.
    private static func regexLiteral(_ value: String) -> String {
        var out = ""
        for ch in value {
            if ch == "*" { out += ".*"; continue }
            let lower = String(ch).lowercased(), upper = String(ch).uppercased()
            if ch.isLetter, lower != upper, lower.count == 1, upper.count == 1 {
                out += "[\(lower)\(upper)]"
            } else if "\\.^$[]()+?{}|/".contains(ch) {
                out += "\\\(ch)"
            } else {
                out.append(ch)
            }
        }
        return "/\(out)/"
    }

    // MARK: - Tokenizer

    /// Whitespace-split, except inside double quotes or parentheses — so
    /// `subject:"weekly digest"` and `from:(a OR b)` each stay one token. An
    /// unterminated quote or paren runs to the end of input.
    private static func tokenize(_ input: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false
        var parenDepth = 0
        for ch in input {
            if ch == "\"" { inQuotes.toggle(); current.append(ch); continue }
            if !inQuotes {
                if ch == "(" { parenDepth += 1 }
                if ch == ")" { parenDepth = max(0, parenDepth - 1) }
            }
            if ch.isWhitespace, !inQuotes, parenDepth == 0 {
                if !current.isEmpty { tokens.append(current); current = "" }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }
}

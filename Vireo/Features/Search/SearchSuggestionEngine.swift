import Foundation

/// One row in the search-field autocomplete dropdown.
struct SearchSuggestion: Identifiable {
    enum Action {
        case insertText(String)     // replace the trailing token, keep typing
        case addChip(SearchChip)    // remove the trailing token, add this chip
    }
    let label: String       // primary text ("from:", "matt@mattblum.com", "is:unread")
    let detail: String?     // secondary text (what the field means, contact name, …)
    let icon: String        // SF Symbol
    let action: Action
    var indent: Bool = false   // member row nested under a domain rollup
    var id: String { label + "|" + (detail ?? "") }
}

/// Pure text → suggestions logic for the search field. Looks only at the LAST
/// token of the typed text (everything before it is already part of the query):
/// a bare/empty token offers fields, `from:`/`to:` offer contacts, `tag:`/`in:`
/// offer index tags, `is:` offers its sugar values. Selecting a *value* becomes a
/// chip; selecting a *field* completes the text so typing continues. A `-` prefix
/// is preserved through either path.
enum SearchSuggestionEngine {

    static let maxSuggestions = 8

    /// The field menu shown for an empty or bare token. `chipValue == nil` means
    /// selecting inserts text (user still types the value); otherwise it's complete
    /// as-is and selecting makes the chip directly.
    private struct FieldSpec {
        let insert: String      // "from:" or "is:unread"
        let detail: String
        let icon: String
        let chip: (field: String, value: String)?
    }

    private static let fields: [FieldSpec] = [
        .init(insert: "from:", detail: "sender contains", icon: "person.crop.circle", chip: nil),
        .init(insert: "to:", detail: "recipient contains", icon: "person.2", chip: nil),
        .init(insert: "subject:", detail: "subject contains", icon: "text.alignleft", chip: nil),
        .init(insert: "tag:", detail: "has tag", icon: "tag", chip: nil),
        .init(insert: "is:unread", detail: "unread mail", icon: "envelope.badge", chip: ("is", "unread")),
        .init(insert: "is:starred", detail: "flagged mail", icon: "star", chip: ("is", "starred")),
        .init(insert: "is:newsletter", detail: "mailing lists & newsletters", icon: "newspaper", chip: ("is", "newsletter")),
        .init(insert: "is:human", detail: "from someone you know", icon: "person.wave.2", chip: ("is", "human")),
        .init(insert: "has:attachment", detail: "with attachments", icon: "paperclip", chip: ("has", "attachment")),
        .init(insert: "after:", detail: "received after a date", icon: "calendar", chip: nil),
        .init(insert: "before:", detail: "received before a date", icon: "calendar.badge.minus", chip: nil),
    ]

    /// `is:` sugar values (they translate to tag queries — see SearchQueryTranslator).
    private static let isValues: [(value: String, detail: String, icon: String)] = [
        ("unread", "unread mail", "envelope.badge"),
        ("read", "read mail", "envelope.open"),
        ("starred", "flagged mail", "star"),
        ("flagged", "flagged mail", "star"),
        ("newsletter", "mailing lists & newsletters", "newspaper"),
        ("human", "from someone you know", "person.wave.2"),
        ("stranger", "human-shaped, unknown sender", "person.fill.questionmark"),
        ("automated", "automated mail & notifications", "gearshape.2"),
    ]

    static func suggest(text: String,
                        contacts: [Contact],
                        tags: [String]) -> [SearchSuggestion] {
        // An empty box suggests nothing — the field auto-focuses on launch, and a
        // menu that appears before the user types reads as a stuck popup. The
        // field menu still offers itself for the NEXT token mid-query (trailing
        // space) and filters as soon as typing starts.
        guard !text.isEmpty else { return [] }
        let token = lastToken(of: text)
        guard !token.contains("\"") else { return [] }   // quoting — don't second-guess

        var t = Substring(token)
        var negated = false
        if t.first == "-" { negated = true; t = t.dropFirst() }

        if let colon = t.firstIndex(of: ":"), t[..<colon].allSatisfy({ $0.isLetter }) {
            let field = t[..<colon].lowercased()
            let partial = String(t[t.index(after: colon)...])
            return valueSuggestions(field: field, partial: partial, negated: negated,
                                    contacts: contacts, tags: tags)
        }
        return fieldSuggestions(partial: String(t), negated: negated)
    }

    // MARK: - Field menu (bare/empty token)

    private static func fieldSuggestions(partial: String, negated: Bool) -> [SearchSuggestion] {
        let p = partial.lowercased()
        let matching = fields.filter { spec in
            guard !p.isEmpty else { return true }
            if spec.insert.hasPrefix(p) { return true }
            // "unread" should surface is:unread — match the value part too.
            if let value = spec.insert.split(separator: ":").last, value.hasPrefix(p) { return true }
            return false
        }
        let sign = negated ? "-" : ""
        return matching.prefix(maxSuggestions).map { spec in
            let action: SearchSuggestion.Action = spec.chip.map {
                .addChip(SearchChip(field: $0.field, value: $0.value, negated: negated))
            } ?? .insertText(sign + spec.insert)
            return SearchSuggestion(label: sign + spec.insert,
                                    detail: negated ? "NOT " + spec.detail : spec.detail,
                                    icon: spec.icon, action: action)
        }
    }

    // MARK: - Value menus (token has a field prefix)

    private static func valueSuggestions(field: String, partial: String, negated: Bool,
                                         contacts: [Contact],
                                         tags: [String]) -> [SearchSuggestion] {
        switch field {
        case "from", "to":
            return senderSuggestions(field: field, partial: partial,
                                     negated: negated, contacts: contacts)
        case "tag", "in":
            let p = partial.lowercased()
            var out: [SearchSuggestion] = []
            // `in:` leads with the two PLACES it scopes to (they translate to
            // the accounts' trash-/junk-role folders — see SearchQueryTranslator);
            // the index tags follow, same as `tag:`.
            if field == "in" {
                out += inPlaces
                    .filter { p.isEmpty || $0.value.hasPrefix(p) }
                    .map { v in
                        SearchSuggestion(label: "in:\(v.value)",
                                         detail: negated ? "NOT " + v.detail : v.detail,
                                         icon: v.icon,
                                         action: .addChip(SearchChip(field: "in", value: v.value,
                                                                     negated: negated)))
                    }
            }
            out += searchableTags(tags)
                .filter { p.isEmpty || $0.lowercased().contains(p) }
                .map { tag in
                    SearchSuggestion(label: "tag:\(tag)", detail: nil, icon: "tag",
                                     action: .addChip(SearchChip(field: "tag", value: tag,
                                                                 negated: negated)))
                }
            return Array(out.prefix(maxSuggestions))
        case "is":
            let p = partial.lowercased()
            return isValues
                .filter { p.isEmpty || $0.value.hasPrefix(p) }
                .map { v in
                    SearchSuggestion(label: "is:\(v.value)",
                                     detail: negated ? "NOT " + v.detail : v.detail,
                                     icon: v.icon,
                                     action: .addChip(SearchChip(field: "is", value: v.value,
                                                                 negated: negated)))
                }
        case "before", "after", "newer", "older":
            // Relative presets; the dropdown also embeds a calendar for exact
            // days (verified live: notmuch accepts today/yesterday/Nd/YYYY-MM-DD).
            let p = partial.lowercased()
            let since = field == "after" || field == "newer"
            return datePresets
                .filter { p.isEmpty || $0.value.hasPrefix(p) }
                .map { preset in
                    SearchSuggestion(label: "\(field):\(preset.value)",
                                     detail: since ? "since \(preset.human)" : "before \(preset.human)",
                                     icon: "calendar",
                                     action: .addChip(SearchChip(field: field, value: preset.value,
                                                                 negated: negated)))
                }
        default:
            return []
        }
    }

    /// `in:` place values — mail that physically lives in the trash-/junk-role
    /// folders (plus the tagged mail; SearchQueryTranslator owns the semantics).
    private static let inPlaces: [(value: String, detail: String, icon: String)] = [
        ("trash", "mail in the Trash folders", "trash"),
        ("spam", "mail in the Spam folders", "xmark.bin"),
    ]

    private static let datePresets: [(value: String, human: String)] = [
        ("today", "today"), ("yesterday", "yesterday"),
        ("7d", "7 days ago"), ("30d", "30 days ago"), ("90d", "90 days ago"),
    ]

    /// The trailing token's date field, if it's asking for a date value — drives
    /// the calendar embedded in the dropdown.
    static func dateField(of text: String) -> (field: String, negated: Bool)? {
        var t = Substring(lastToken(of: text))
        var negated = false
        if t.first == "-" { negated = true; t = t.dropFirst() }
        guard let colon = t.firstIndex(of: ":"),
              t[..<colon].allSatisfy({ $0.isLetter }) else { return nil }
        let field = t[..<colon].lowercased()
        guard ["before", "after", "newer", "older", "date"].contains(field) else { return nil }
        return (field, negated)
    }

    // MARK: - Sender suggestions (contacts + domain rollups)

    /// Senders can hit 10 rows: a rollup + its members is taller than a flat list
    /// but that's the whole point.
    private static let maxSenderSuggestions = 10
    private static let maxDomains = 2
    private static let maxMembersPerDomain = 5

    /// Contact completion for `from:`/`to:` — and when the partial reads as a
    /// DOMAIN we know (`cedarvale`, `cedarvaleschool.org`, `*@lake…`, or the
    /// part after "@" in a typed address), lead with a domain rollup row
    /// ("everyone at this domain") followed by its known members, indented. The
    /// live-count pass then prices each row: domain total on the rollup,
    /// per-sender counts on the members.
    private static func senderSuggestions(field: String, partial: String, negated: Bool,
                                          contacts: [Contact]) -> [SearchSuggestion] {
        var out: [SearchSuggestion] = []
        var shown = Set<String>()

        func memberRow(_ c: Contact, indent: Bool) -> SearchSuggestion {
            shown.insert(c.address)
            return SearchSuggestion(label: c.address, detail: c.name,
                                    icon: "person.crop.circle",
                                    action: .addChip(SearchChip(field: field, value: c.address,
                                                                negated: negated)),
                                    indent: indent)
        }

        // Domain rollups. The needle: the domain part of a typed address, else the
        // partial stripped of wildcard/@ prefixes.
        let raw = partial.lowercased()
        let needle = raw.contains("@")
            ? String(raw.suffix(from: raw.index(after: raw.lastIndex(of: "@")!)))
            : raw.trimmingCharacters(in: CharacterSet(charactersIn: "*@"))
        var rolledDomains = Set<String>()
        if needle.count >= 2 {
            var domains: [String] = []   // ranked-contact order, deduped
            for c in contacts {
                guard let at = c.address.lastIndex(of: "@") else { continue }
                let domain = String(c.address[c.address.index(after: at)...])
                if domain.contains(needle), !domains.contains(domain) { domains.append(domain) }
            }
            for domain in domains.prefix(maxDomains) {
                let members = contacts.filter { $0.address.hasSuffix("@" + domain) }
                guard !members.isEmpty else { continue }
                rolledDomains.insert(domain)
                out.append(SearchSuggestion(label: domain, detail: "everyone at this domain",
                                            icon: "at.circle",
                                            action: .addChip(SearchChip(field: field,
                                                                        value: "*@" + domain,
                                                                        negated: negated))))
                out += members.prefix(maxMembersPerDomain).map { memberRow($0, indent: true) }
            }
        }

        // Individual fuzzy matches — skipping anyone whose domain is already rolled
        // up: overflow members must not leak back in as flat rows below their own
        // rollup (its count already covers them; typing more letters reaches them).
        for c in ContactMatcher(contacts: contacts).match(partial) where !shown.contains(c.address) {
            guard out.count < maxSenderSuggestions else { break }
            if let at = c.address.lastIndex(of: "@"),
               rolledDomains.contains(String(c.address[c.address.index(after: at)...])) { continue }
            out.append(memberRow(c, indent: false))
        }
        return Array(out.prefix(maxSenderSuggestions))
    }

    /// Tags worth suggesting — the assistant/pipeline bookkeeping tags would only
    /// confuse a search menu.
    static func searchableTags(_ tags: [String]) -> [String] {
        // `screened`/`automated`/`known` are the SenderScreener's verdict tags —
        // surfaced as `is:human`/`is:stranger`/`is:automated`, not raw tags.
        tags.filter { !$0.hasPrefix("llm-") && !$0.hasSuffix("-checked")
            && $0 != "screened" && $0 != "automated" && $0 != "known" }.sorted()
    }

    // MARK: - Token → chip promotion (Enter / trailing space)

    /// Fields a typed token may promote to a chip for. Broader than the suggestion
    /// menus — anything the translator understands qualifies.
    private static let promotableFields: Set<String> = [
        "from", "to", "subject", "tag", "is", "in", "has", "with", "newer", "older",
        "after", "before", "folder", "path", "date", "body", "mid", "thread",
    ]

    /// The chip for a fully-typed `field:value` token, or nil when the token isn't
    /// one (bare word, unknown field, empty value, or an unterminated quote — the
    /// user is still mid-phrase). Surrounding quotes are unwrapped; `SearchChip`
    /// re-quotes when needed.
    static func chip(fromToken token: String) -> SearchChip? {
        var t = Substring(token)
        var negated = false
        if t.first == "-" { negated = true; t = t.dropFirst() }

        guard t.filter({ $0 == "\"" }).count.isMultiple(of: 2) else { return nil }
        guard let colon = t.firstIndex(of: ":"), colon != t.startIndex,
              t[..<colon].allSatisfy({ $0.isLetter }),
              promotableFields.contains(t[..<colon].lowercased()) else { return nil }

        var value = String(t[t.index(after: colon)...])
        if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        guard !value.isEmpty else { return nil }
        return SearchChip(field: t[..<colon].lowercased(), value: value, negated: negated)
    }

    // MARK: - Query compilation (chips + text → notmuch terms)

    /// Include-chips on the SAME identity field OR together by default —
    /// `from:a from:b` as an intersection is always empty, and Datadog/Notion
    /// treat same-facet filters as "any of". Other fields default to AND
    /// (unread AND flagged is meaningful). Excludes always AND.
    private static let orFields: Set<String> = ["from", "to"]

    /// Default per-field-group combinator; the chips strip's and/or toggle
    /// overrides it via `groupOperators`.
    static func defaultGroupOperator(for field: String) -> String {
        orFields.contains(field) ? "or" : "and"
    }

    /// The single place chips + typed text become a notmuch query string:
    /// includes grouped per field (combined with that group's operator), then
    /// excludes, then the typed text. `groupOperators` holds the user's explicit
    /// per-field and/or choices (the strip's toggle); absent fields use defaults.
    static func compile(chips: [SearchChip], typedText: String,
                        newsletterSenders: [String] = [],
                        trashFolderPaths: [String] = [],
                        junkFolderPaths: [String] = [],
                        groupOperators: [String: String] = [:]) -> String {
        func translate(_ s: String) -> String {
            SearchQueryTranslator.translate(s, newsletterSenders: newsletterSenders,
                                            trashFolderPaths: trashFolderPaths,
                                            junkFolderPaths: junkFolderPaths)
        }
        var parts: [String] = []
        var fieldOrder: [String] = []
        var byField: [String: [SearchChip]] = [:]
        for chip in chips where !chip.negated {
            if byField[chip.field] == nil { fieldOrder.append(chip.field) }
            byField[chip.field, default: []].append(chip)
        }
        for field in fieldOrder {
            let translated = byField[field]!.map { translate($0.queryToken) }
            let op = groupOperators[field] ?? defaultGroupOperator(for: field)
            if translated.count > 1, op == "or" {
                parts.append("(" + translated.joined(separator: " or ") + ")")
            } else {
                parts.append(contentsOf: translated)   // AND = plain adjacency
            }
        }
        for chip in chips where chip.negated { parts.append(translate(chip.queryToken)) }
        let typed = typedText.trimmingCharacters(in: .whitespaces)
        if !typed.isEmpty { parts.append(translate(typed)) }
        return parts.joined(separator: " ")
    }

    /// The melt-to-raw text: the search re-expressed in FRIENDLY syntax
    /// (`from:(*@a.org OR *@b.org) -from:x is:newsletter rates`), not compiled
    /// notmuch — a human edits this; the translator compiles it at query time
    /// exactly as it would have compiled the chips. Falls back to a chip's plain
    /// token when a group member can't live inside `field:(…)` (spaces/quotes
    /// would break the group tokenizer).
    static func friendlyText(chips: [SearchChip], typedText: String,
                             groupOperators: [String: String] = [:]) -> String {
        var parts: [String] = []
        var fieldOrder: [String] = []
        var byField: [String: [SearchChip]] = [:]
        for chip in chips where !chip.negated {
            if byField[chip.field] == nil { fieldOrder.append(chip.field) }
            byField[chip.field, default: []].append(chip)
        }
        for field in fieldOrder {
            let group = byField[field]!
            let op = groupOperators[field] ?? defaultGroupOperator(for: field)
            let groupable = group.allSatisfy { !$0.value.contains(" ") && !$0.value.contains("\"") }
            if group.count > 1, op == "or", groupable {
                parts.append("\(field):(" + group.map(\.value).joined(separator: " OR ") + ")")
            } else {
                parts.append(contentsOf: group.map(\.queryToken))
            }
        }
        for chip in chips where chip.negated { parts.append(chip.queryToken) }
        let typed = typedText.trimmingCharacters(in: .whitespaces)
        if !typed.isEmpty { parts.append(typed) }
        return parts.joined(separator: " ")
    }

    /// The compiled search terms you'd have after ACCEPTING `chip`: current chips
    /// + typed text WITHOUT the trailing token (that's the partial the chip
    /// completes — keeping it would double-filter, e.g. "from:sun" AND
    /// "from:sales3@sunflycargo.cn" counts zero) + the chip itself. Same-field
    /// OR applies, so a second domain rollup's count previews the UNION. The
    /// dropdown ANDs this under the sidebar scope for its live counts.
    static func projectedQueryTerms(accepting chip: SearchChip,
                                    currentChips: [SearchChip],
                                    typedText: String,
                                    newsletterSenders: [String] = [],
                                    trashFolderPaths: [String] = [],
                                    junkFolderPaths: [String] = [],
                                    groupOperators: [String: String] = [:]) -> String {
        compile(chips: currentChips + [chip],
                typedText: head(of: typedText).trimmingCharacters(in: .whitespaces),
                newsletterSenders: newsletterSenders,
                trashFolderPaths: trashFolderPaths,
                junkFolderPaths: junkFolderPaths,
                groupOperators: groupOperators)
    }

    /// True when the trailing token is asking for contact completion — used to
    /// show a "Loading contacts…" row instead of a silently empty dropdown while
    /// the contact list is still being built (first-ever launch).
    static func wantsContacts(_ text: String) -> Bool {
        var t = Substring(lastToken(of: text))
        if t.first == "-" { t = t.dropFirst() }
        return t.hasPrefix("from:") || t.hasPrefix("to:")
    }

    // MARK: - Raw-query mode

    /// True when the typed text uses query syntax chips can't represent — paren
    /// groups, quoted phrases, regex, boolean operators. Home-Assistant rule: once
    /// you're writing raw query language, the text IS the interface; we indicate
    /// the mode instead of pretending to parse it back into chips.
    static func isRawQuerySyntax(_ text: String) -> Bool {
        if text.contains("(") || text.contains("\"") || text.contains("/") { return true }
        let words = text.lowercased().split(whereSeparator: { $0.isWhitespace })
        return words.contains { ["or", "and", "not", "xor"].contains($0) }
    }

    // MARK: - Token helpers (shared with the accept path in SearchBarView)

    /// The text after the last whitespace — what the user is currently typing.
    static func lastToken(of text: String) -> String {
        guard let i = text.lastIndex(where: { $0.isWhitespace }) else { return text }
        return String(text[text.index(after: i)...])
    }

    /// Everything up to (and including) the last whitespace — kept when a
    /// suggestion replaces or consumes the trailing token.
    static func head(of text: String) -> String {
        guard let i = text.lastIndex(where: { $0.isWhitespace }) else { return "" }
        return String(text[...i])
    }
}

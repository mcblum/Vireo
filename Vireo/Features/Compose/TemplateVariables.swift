import AppKit

/// Template variables (0.0.55, Matt's rulings 2026-07-30): the compose
/// dialect of the app's one variable grammar — double braces, like
/// WorkflowTemplate, but phrase names are allowed ("{{Meeting date}}")
/// because these names ARE the form labels, and no fallback chains (a
/// compose fill-in has no second source to fall back to).
///
/// Two tiers, the Superhuman/Spark/Mimestream consensus:
/// - AUTO variables ({{to.first}}, {{to.name}}, {{my.name}}, {{date}}) resolve
///   silently from the draft at insertion time; unresolvable ones (no
///   recipient yet) join the fill flow like custom fields.
/// - CUSTOM variables raise the FOOTER fill flow: the body inserts with the
///   tokens still literal, the message pane locks, the current token
///   highlights, and the footer walks the fields Typeform-style. A field
///   skipped keeps its token LITERAL — visible, and caught again by the
///   send-time placeholder warning.
///
/// TYPED fields (the TextExpander primitive set, ruled 2026-07-30 — no
/// nested/optional sections yet): `{{Name}}` = single-line text,
/// `{{Name:multiline}}`, `{{Name:choice:Option A|Option B}}`, `{{Name:date}}`.
/// An unknown "type" is NOT an error — the whole inner text becomes the name
/// (so "{{Re: the thing}}" stays a legal phrase name).
///
/// Pure string/attributed-string logic — no AppState, fully unit-tested.
enum TemplateVariables {

    /// The auto vocabulary, resolved from the draft. Names are lowercase and
    /// dotted; matching is case-insensitive so {{To.First}} works.
    static let autoNames = ["to.first", "to.name", "my.first", "my.name", "date"]

    /// One fill-in field: its label/name, input kind, and (for text kinds) an
    /// optional default the fill bar prefills.
    struct Field: Equatable, Identifiable {
        enum Kind: Equatable {
            case text
            case multiline
            case choice([String])
            case date(DateFormat)
            /// A PARTIAL — another template embedded by name ({{embed:Disclaimer}},
            /// ruled 2026-07-30). Expanded BEFORE field derivation, so an
            /// embedded template's own blanks join the fill flow like inline
            /// ones. Never a fill field itself (customFields filters it); an
            /// unexpandable reference (missing template / cycle) stays literal
            /// and the send-time placeholder confirm catches it.
            case embed(String)
        }
        let name: String
        let kind: Kind
        var defaultValue: String?
        var id: String { name.lowercased() }

        init(name: String, kind: Kind, defaultValue: String? = nil) {
            self.name = name
            self.kind = kind
            self.defaultValue = defaultValue
        }
    }

    /// A date field's output style ({{When:date:short}} etc.; ruled
    /// 2026-07-30 — including date+time, "our call at {{When}}"). The raw
    /// value rides the token; unknown values fall back to .long.
    enum DateFormat: String, CaseIterable {
        case long
        case short
        case iso
        case longTime = "long-time"
        case shortTime = "short-time"

        var includesTime: Bool { self == .longTime || self == .shortTime }

        func string(from date: Date) -> String {
            switch self {
            case .long:      return date.formatted(date: .long, time: .omitted)
            case .short:     return date.formatted(date: .numeric, time: .omitted)
            case .iso:       return date.formatted(.iso8601.year().month().day())
            case .longTime:  return date.formatted(date: .long, time: .shortened)
            case .shortTime: return date.formatted(date: .numeric, time: .shortened)
            }
        }

        /// Picker label with a live example — the format names mean nothing
        /// without one.
        var label: String {
            let example = string(from: Date(timeIntervalSince1970: 1_785_500_000))
            switch self {
            case .long:      return "Long — \(example)"
            case .short:     return "Short — \(example)"
            case .iso:       return "ISO — \(example)"
            case .longTime:  return "Long + time — \(example)"
            case .shortTime: return "Short + time — \(example)"
            }
        }
    }

    /// One token: {{ inner }} where inner starts with a letter; the inner text
    /// is then parsed for an optional :type[:options] suffix (parseToken).
    private static let tokenRegex = try? NSRegularExpression(
        pattern: "\\{\\{\\s*([A-Za-z][^{}]*?)\\s*\\}\\}")

    /// Parse a token's inner text into a Field. "Name", "Name:type", or
    /// "Name:choice:A|B|C". A second segment that isn't a known type keyword
    /// means the colon was part of a phrase name — the whole inner is the name.
    static func parseToken(_ inner: String) -> Field {
        let parts = inner.split(separator: ":", maxSplits: 2,
                                omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        // {{embed:Name}} — "embed" leads (a reference, not a name:type field).
        // The remainder is the referenced template's NAME taken VERBATIM from
        // the inner text (not reassembled from trimmed parts — that ate the
        // space in "Re: Legal"), colons included.
        if let firstColon = inner.firstIndex(of: ":"),
           inner[..<firstColon].trimmingCharacters(in: .whitespaces).lowercased() == "embed" {
            let ref = String(inner[inner.index(after: firstColon)...])
                .trimmingCharacters(in: .whitespaces)
            if !ref.isEmpty { return Field(name: ref, kind: .embed(ref)) }
        }
        if parts.count >= 2, !parts[0].isEmpty {
            // The optional third segment: a DEFAULT for text kinds, the
            // option list for choice.
            let payload = parts.count > 2 ? parts[2] : ""
            switch parts[1].lowercased() {
            case "text":
                return Field(name: parts[0], kind: .text,
                             defaultValue: payload.isEmpty ? nil : payload)
            case "multiline":
                return Field(name: parts[0], kind: .multiline,
                             defaultValue: payload.isEmpty ? nil : payload)
            case "date":
                return Field(name: parts[0],
                             kind: .date(DateFormat(rawValue: payload.lowercased()) ?? .long))
            case "choice":
                let options = payload
                    .split(separator: "|")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                return Field(name: parts[0], kind: .choice(options))
            default:
                break
            }
        }
        return Field(name: inner, kind: .text)
    }

    /// The inverse of `parseToken` — the token string a Field serializes to
    /// (what the builder widget writes back into the body). Plain text with
    /// no default stays the bare "{{Name}}" form.
    static func tokenString(for field: Field) -> String {
        switch field.kind {
        case .text:
            if let d = field.defaultValue, !d.isEmpty { return "{{\(field.name):text:\(d)}}" }
            return "{{\(field.name)}}"
        case .multiline:
            if let d = field.defaultValue, !d.isEmpty { return "{{\(field.name):multiline:\(d)}}" }
            return "{{\(field.name):multiline}}"
        case .choice(let options):
            return "{{\(field.name):choice:\(options.joined(separator: "|"))}}"
        case .date(let format):
            return format == .long ? "{{\(field.name):date}}"
                                   : "{{\(field.name):date:\(format.rawValue)}}"
        case .embed(let ref):
            return "{{embed:\(ref)}}"
        }
    }

    /// Expand every {{embed:Name}} partial by splicing the referenced
    /// template's rich body in place of the token (recursively — an embedded
    /// template's own embeds expand too). Cycles and missing references stay
    /// LITERAL (the send-time placeholder confirm is the backstop); depth is
    /// capped as a belt against pathological chains. Pure; the caller
    /// provides the name→body lookup (case-insensitive matching is the
    /// caller's choice) and SEEDS `visited` with the ROOT template's own
    /// lowercased name — the function can't know it, and without the seed an
    /// A→B→A chain expands one level too deep before the guard bites.
    static func expandingEmbeds(in body: NSAttributedString,
                                lookup: (String) -> NSAttributedString?,
                                visited: Set<String> = [],
                                depth: Int = 0) -> NSAttributedString {
        guard depth < 5, body.string.contains("{{"), let regex = tokenRegex else { return body }
        let ns = body.string as NSString
        let matches = regex.matches(in: body.string, range: NSRange(location: 0, length: ns.length))
        let result = NSMutableAttributedString(attributedString: body)
        var changed = false
        for match in matches.reversed() {
            let field = parseToken(ns.substring(with: match.range(at: 1)))
            guard case .embed(let ref) = field.kind else { continue }
            let key = ref.lowercased()
            guard !visited.contains(key), let embedded = lookup(ref) else { continue }
            let expanded = expandingEmbeds(in: embedded, lookup: lookup,
                                           visited: visited.union([key]), depth: depth + 1)
            result.replaceCharacters(in: match.range, with: expanded)
            changed = true
        }
        return changed ? result : body
    }

    /// Parse a full "{{…}}" token string (the builder widget's input when a
    /// token is clicked). nil when it isn't a well-formed token.
    static func parseTokenString(_ token: String) -> Field? {
        guard token.hasPrefix("{{"), token.hasSuffix("}}") else { return nil }
        let inner = String(token.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
        guard inner.first?.isLetter == true else { return nil }
        return parseToken(inner)
    }

    /// Every token's character range, any name — the template editor's
    /// click-to-edit hit test.
    static func allTokenRanges(in string: String) -> [NSRange] {
        guard string.contains("{{"), let regex = tokenRegex else { return [] }
        return regex.matches(in: string,
                             range: NSRange(location: 0, length: (string as NSString).length))
            .map(\.range)
    }

    /// Every field in `string`, first-appearance order, deduped
    /// case-insensitively by NAME (the first spelling AND first kind win).
    static func fields(in string: String) -> [Field] {
        guard string.contains("{{"), let regex = tokenRegex else { return [] }
        let ns = string as NSString
        var seen = Set<String>()
        var out: [Field] = []
        for match in regex.matches(in: string, range: NSRange(location: 0, length: ns.length)) {
            let field = parseToken(ns.substring(with: match.range(at: 1)))
            if seen.insert(field.name.lowercased()).inserted { out.append(field) }
        }
        return out
    }

    /// Every token NAME in `string` (fields, names only — kept for callers
    /// that don't care about kinds).
    static func tokens(in string: String) -> [String] {
        fields(in: string).map(\.name)
    }

    /// The character ranges of every token whose parsed name matches
    /// (case-insensitive) — the footer fill's highlight + replace targets.
    static func tokenRanges(named name: String, in string: String) -> [NSRange] {
        guard string.contains("{{"), let regex = tokenRegex else { return [] }
        let ns = string as NSString
        return regex.matches(in: string, range: NSRange(location: 0, length: ns.length))
            .filter { parseToken(ns.substring(with: $0.range(at: 1))).name.lowercased() == name.lowercased() }
            .map(\.range)
    }

    /// The auto values resolvable RIGHT NOW from the draft. Only non-empty
    /// resolutions are included — an unresolvable auto variable joins the
    /// form instead of silently rendering blank.
    static func autoValues(to recipients: [EmailAddress],
                           myName: String?,
                           now: Date = Date()) -> [String: String] {
        var values: [String: String] = [:]
        if let first = recipients.first {
            let display = first.display.trimmingCharacters(in: .whitespaces)
            // A display that is just the address has no usable "name".
            if !display.isEmpty, display != first.address {
                values["to.name"] = display
                if let word = display.split(separator: " ").first {
                    values["to.first"] = String(word)
                }
            }
        }
        if let myName, !myName.trimmingCharacters(in: .whitespaces).isEmpty {
            values["my.name"] = myName
            if let word = myName.trimmingCharacters(in: .whitespaces).split(separator: " ").first {
                values["my.first"] = String(word)
            }
        }
        values["date"] = now.formatted(date: .long, time: .omitted)
        return values
    }

    /// The fill flow's fields: every CUSTOM token across subject + body
    /// (subject first — it renders above the body in the mail). Auto names
    /// are NEVER fill fields, resolved or not (Matt's field find 2026-07-30:
    /// the flow stopped on an unresolvable {{to.first}} and asked the user to
    /// type the thing that's supposed to be automatic) — an unresolved auto
    /// token stays visible in the body and resolves LIVE the moment the
    /// draft can answer it (recipient chipped; see ComposeView's
    /// resolveAutoTokens), with the send-time placeholder warning as the
    /// backstop for the never-resolvable.
    static func customFields(subject: String?, body: String,
                             auto: [String: String]) -> [Field] {
        let autoSet = Set(autoNames)
        return fields(in: (subject ?? "") + "\n" + body)
            .filter { !autoSet.contains($0.name.lowercased()) }
            // Embeds are expanded BEFORE field derivation — one left literal
            // means a missing/cyclic reference; never ask the user to "fill"
            // it (the send-time confirm surfaces it instead).
            .filter { if case .embed = $0.kind { return false } else { return true } }
    }

    /// Render a plain string: tokens whose PARSED (case-insensitive) name has
    /// a NON-EMPTY value are replaced — every decoration of the same name
    /// gets the one value; everything else stays literal.
    static func renderString(_ string: String, values: [String: String]) -> String {
        guard string.contains("{{"), let regex = tokenRegex else { return string }
        let map = lowercasedMap(values)
        let ns = string as NSString
        var out = ""
        var cursor = 0
        for match in regex.matches(in: string, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let name = parseToken(ns.substring(with: match.range(at: 1))).name.lowercased()
            if let value = map[name], !value.isEmpty {
                out += value
            } else {
                out += ns.substring(with: match.range)   // unfilled → literal, visible
            }
            cursor = match.range.location + match.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }

    /// Render an attributed body: each replaced token takes the attributes at
    /// its own start (so a token inside a quote block renders as quote text),
    /// replacements run in REVERSE so earlier ranges stay valid. Names in
    /// `liveNames` (the auto tier) get a PMAutoVar payload — the run stays a
    /// LIVE token that re-resolves on recipient change until the user edits it.
    static func render(_ body: NSAttributedString, values: [String: String],
                       liveNames: Set<String> = []) -> NSAttributedString {
        guard body.string.contains("{{"), let regex = tokenRegex else { return body }
        let map = lowercasedMap(values)
        let live = Set(liveNames.map { $0.lowercased() })
        let result = NSMutableAttributedString(attributedString: body)
        let ns = body.string as NSString
        let matches = regex.matches(in: body.string, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            let name = parseToken(ns.substring(with: match.range(at: 1))).name.lowercased()
            guard let value = map[name], !value.isEmpty else { continue }
            var attrs = result.attributes(at: match.range.location, effectiveRange: nil)
                .filter { $0.key != .attachment && $0.key != .pmInlineImage }
            if live.contains(name) {
                attrs[.pmAutoVar] = PMAutoVar(name: name, expected: value)
            }
            result.replaceCharacters(in: match.range,
                                     with: NSAttributedString(string: value, attributes: attrs))
        }
        return result
    }

    /// Refresh the LIVE auto-variable runs against fresh values: an untouched
    /// run (text == expected) whose value changed re-resolves; a run the user
    /// edited demotes to plain prose (attribute stripped — their words win); a
    /// run whose variable has no current value keeps its last text AND its
    /// payload (it re-resolves when the answer comes back). Returns nil when
    /// nothing changed. Pure — the controller wraps it in withEdit.
    static func refreshedAutoVars(in body: NSAttributedString,
                                  values: [String: String]) -> NSAttributedString? {
        guard body.length > 0 else { return nil }
        let map = lowercasedMap(values)
        var runs: [(NSRange, PMAutoVar)] = []
        body.enumerateAttribute(.pmAutoVar, in: NSRange(location: 0, length: body.length)) { v, r, _ in
            if let payload = v as? PMAutoVar { runs.append((r, payload)) }
        }
        guard !runs.isEmpty else { return nil }
        let result = NSMutableAttributedString(attributedString: body)
        let ns = body.string as NSString
        var changed = false
        for (range, payload) in runs.reversed() {
            let current = ns.substring(with: range)
            if current != payload.expected {
                result.removeAttribute(.pmAutoVar, range: range)
                changed = true
            } else if let fresh = map[payload.name.lowercased()], !fresh.isEmpty,
                      fresh != payload.expected {
                var attrs = result.attributes(at: range.location, effectiveRange: nil)
                attrs[.pmAutoVar] = PMAutoVar(name: payload.name, expected: fresh)
                result.replaceCharacters(in: range,
                                         with: NSAttributedString(string: fresh, attributes: attrs))
                changed = true
            }
        }
        return changed ? result : nil
    }

    /// Send-time backstop: does any token remain? (Skipped form fields and
    /// hand-typed placeholders — the Superhuman warn-before-send behavior.)
    static func containsUnfilledToken(_ string: String) -> Bool {
        guard string.contains("{{"), let regex = tokenRegex else { return false }
        return regex.firstMatch(in: string,
                                range: NSRange(location: 0, length: (string as NSString).length)) != nil
    }

    private static func lowercasedMap(_ values: [String: String]) -> [String: String] {
        var map: [String: String] = [:]
        for (k, v) in values { map[k.lowercased()] = v }
        return map
    }
}

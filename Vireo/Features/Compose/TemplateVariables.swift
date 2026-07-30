import AppKit

/// Template variables (0.0.55, Matt's ruling 2026-07-30): the compose dialect
/// of the app's one variable grammar — double braces, like WorkflowTemplate,
/// but phrase names are allowed ("{{Meeting date}}") because these names ARE
/// the form labels, and no fallback chains (a compose fill-in has no second
/// source to fall back to).
///
/// Two tiers, the Superhuman/Spark/Mimestream consensus:
/// - AUTO variables ({{to.first}}, {{to.name}}, {{my.name}}, {{date}}) resolve
///   silently from the draft at insertion time; unresolvable ones (no
///   recipient yet) join the form like custom fields.
/// - CUSTOM variables (any other name) raise the fill-in form sheet before
///   the body inserts. A field left empty keeps its token LITERAL in the
///   body — visible, and caught again by the send-time placeholder warning.
///
/// Pure string/attributed-string logic — no AppState, fully unit-tested.
enum TemplateVariables {

    /// The auto vocabulary, resolved from the draft. Names are lowercase and
    /// dotted; matching is case-insensitive so {{To.First}} works.
    static let autoNames = ["to.first", "to.name", "my.name", "date"]

    /// One token: {{ name }} where name starts with a letter and may contain
    /// letters, digits, spaces, dots, underscores, hyphens (trimmed).
    private static let tokenRegex = try? NSRegularExpression(
        pattern: "\\{\\{\\s*([A-Za-z][A-Za-z0-9 ._-]*?)\\s*\\}\\}")

    /// Every token name in `string`, first-appearance order, deduped
    /// case-insensitively (the first spelling wins — it becomes the label).
    static func tokens(in string: String) -> [String] {
        guard string.contains("{{"), let regex = tokenRegex else { return [] }
        let ns = string as NSString
        var seen = Set<String>()
        var out: [String] = []
        for match in regex.matches(in: string, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: match.range(at: 1))
            if seen.insert(name.lowercased()).inserted { out.append(name) }
        }
        return out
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
        }
        values["date"] = now.formatted(date: .long, time: .omitted)
        return values
    }

    /// The form's fields: every token across subject + body (subject first —
    /// it renders above the body in the mail) that the auto values can't
    /// resolve. Case-insensitive against the auto map.
    static func customFields(subject: String?, body: String,
                             auto: [String: String]) -> [String] {
        let resolved = Set(auto.keys.map { $0.lowercased() })
        return tokens(in: (subject ?? "") + "\n" + body)
            .filter { !resolved.contains($0.lowercased()) }
    }

    /// Render a plain string: tokens whose (case-insensitive) name has a
    /// NON-EMPTY value are replaced; everything else stays literal.
    static func renderString(_ string: String, values: [String: String]) -> String {
        guard string.contains("{{"), let regex = tokenRegex else { return string }
        let map = lowercasedMap(values)
        let ns = string as NSString
        var out = ""
        var cursor = 0
        for match in regex.matches(in: string, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let name = ns.substring(with: match.range(at: 1)).lowercased()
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
    /// replacements run in REVERSE so earlier ranges stay valid.
    static func render(_ body: NSAttributedString, values: [String: String]) -> NSAttributedString {
        guard body.string.contains("{{"), let regex = tokenRegex else { return body }
        let map = lowercasedMap(values)
        let result = NSMutableAttributedString(attributedString: body)
        let ns = body.string as NSString
        let matches = regex.matches(in: body.string, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            let name = ns.substring(with: match.range(at: 1)).lowercased()
            guard let value = map[name], !value.isEmpty else { continue }
            let attrs = result.attributes(at: match.range.location, effectiveRange: nil)
                .filter { $0.key != .attachment && $0.key != .pmInlineImage }
            result.replaceCharacters(in: match.range,
                                     with: NSAttributedString(string: value, attributes: attrs))
        }
        return result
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

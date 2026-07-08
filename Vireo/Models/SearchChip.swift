import Foundation

/// One structured search token — the chip form of `field:value`, negatable.
/// Chips come from the include/exclude affordances (context menus on senders,
/// domains, …) and render as pills in the search bar. They compile through
/// `SearchQueryTranslator` exactly like typed text, so a wildcard value
/// ("*sunflycargo.cn") means the same thing either way.
struct SearchChip: Identifiable, Hashable, Codable {
    let id: UUID
    let field: String        // "from", "tag", "subject", …
    let value: String        // may contain * wildcards ("*sunflycargo.cn")
    let negated: Bool        // exclude instead of include

    init(field: String, value: String, negated: Bool = false, id: UUID = UUID()) {
        self.id = id
        self.field = field
        self.value = value
        self.negated = negated
    }

    /// The typed-syntax equivalent, joined with the rest of the search text and fed
    /// through `SearchQueryTranslator`. Values with spaces are quoted (embedded
    /// quotes are dropped — they can't be escaped in notmuch query syntax).
    var queryToken: String {
        let clean = value.replacingOccurrences(of: "\"", with: "")
        let v = clean.contains(" ") ? "\"\(clean)\"" : clean
        return (negated ? "-" : "") + field + ":" + v
    }

    /// The opposite polarity, same identity — include ↔ exclude flips in place
    /// (stable `id` keeps SwiftUI from tearing down the pill mid-animation).
    func toggled() -> SearchChip {
        SearchChip(field: field, value: value, negated: !negated, id: id)
    }
}

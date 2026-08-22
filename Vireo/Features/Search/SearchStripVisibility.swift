import Foundation

/// Per-view visibility of the structured-query chip band (SearchChipsStrip).
/// A Nest IS its query — the conditions always apply — but a hand-tuned smart
/// mailbox you use daily doesn't need its whole definition unrolled as a wall
/// of pills every time you open it. Hidden views collapse the band to a slim
/// "N conditions" pill; the choice is remembered by the stable sidebar id, so
/// it survives both view switches and relaunches.
///
/// Pure and static (the doctrine: logic on a helper, not AppState) — the view
/// owns one `@AppStorage` string and passes it through these. Storage is a
/// JSON array of view ids: ids are free-form ("saved:…", folder paths), so a
/// joined-string format would corrupt on an id containing the separator.
enum SearchStripVisibility {
    static let storageKey = "searchChipsHiddenViews"

    /// Whether the strip is collapsed in `view`. No selection = the default
    /// surface, never collapsed.
    static func isHidden(in raw: String, view: String?) -> Bool {
        guard let view else { return false }
        return decode(raw).contains(view)
    }

    /// The stored value with `view`'s visibility flipped. Returns the input
    /// unchanged when there is no view to key on.
    static func toggling(_ raw: String, view: String?) -> String {
        guard let view else { return raw }
        var set = decode(raw)
        if set.contains(view) { set.remove(view) } else { set.insert(view) }
        return encode(set)
    }

    /// Deterministic (sorted) so equal sets always encode identically.
    static func encode(_ views: Set<String>) -> String {
        let data = (try? JSONEncoder().encode(views.sorted())) ?? Data()
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    /// Empty or malformed storage decodes to "nothing hidden" — never throws.
    static func decode(_ raw: String) -> Set<String> {
        guard let data = raw.data(using: .utf8),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(list)
    }
}

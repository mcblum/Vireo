import Foundation

/// A short preview of a template's body for the slash menu's Templates rows
/// (design review, 0.0.76: "preview longer templates... show the first ~3
/// lines in the subtitle slot"). Pure string logic, kept separate from
/// `Template` (an AppKit-importing model carrying an `NSAttributedString`) so
/// it's trivial to test against plain strings.
enum TemplatePreview {
    /// The first `maxLines` non-empty lines of `body`, each collapsed to
    /// whitespace-trimmed plain text and joined with " · ", the whole thing
    /// capped at `maxLength` characters with an ellipsis. Empty input yields
    /// an empty string — the caller (the slash row) treats that as "no
    /// subtitle" rather than rendering a blank line.
    static func preview(of body: String, maxLines: Int = 3, maxLength: Int = 90) -> String {
        let lines = body
            .components(separatedBy: CharacterSet(charactersIn: "\n\u{2028}"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .prefix(maxLines)
        let joined = lines.joined(separator: " · ")
        guard joined.count > maxLength else { return joined }
        let cut = joined.index(joined.startIndex, offsetBy: maxLength)
        return joined[..<cut].trimmingCharacters(in: .whitespaces) + "…"
    }
}

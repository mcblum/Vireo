import Foundation

/// Input-time markdown shortcuts — the Notion/Obsidian way to format. The format
/// bar is the fallback, not the main path. Block transforms fire when the marker
/// + space is typed at the start of a line.
///
///   # ␣  → Heading 1     ## ␣ → Heading 2     > ␣ → Quote
///
/// (Inline pair shortcuts like **bold** are a planned follow-up.)
enum MarkdownShortcut {
    /// Longest markers first so "## " isn't shadowed by "# ".
    static let blockPrefixes: [(prefix: String, style: BlockStyle)] = [
        ("## ", .heading2),
        ("# ",  .heading1),
        ("> ",  .quote),
        ("- ",  .bulletList),
        ("* ",  .bulletList),
        ("1. ", .numberedList),
    ]
}

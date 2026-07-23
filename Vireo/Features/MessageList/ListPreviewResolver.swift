import Foundation

/// Decides what text a message-list row's preview line shows.
///
/// Three sources feed one line: the assistant's summary, the message's own
/// opening characters (SnippetStore), and nothing. The rule is small but it was
/// spread across `rebuildVerdicts` as inline conditionals, where the case that
/// actually dominates a real mailbox went unhandled — mail past
/// `assistantBacklogCap` is watermarked `llm-reviewed` WITHOUT ever being
/// scanned, so it has no summary and never will, and those rows rendered a tall
/// row with an empty second line.
enum ListPreviewResolver {

    /// - Parameters:
    ///   - summary: the assistant's summary for the message ("" when there is none).
    ///   - snippet: the message's opening characters, if the store has them yet.
    ///   - bodyPreferred: Appearance ▸ "First characters of the message" (or no
    ///     assistant summaries at all) — the snippet REPLACES the summary rather
    ///     than backing it up.
    /// - Returns: the line to render; "" means render no preview line.
    static func line(summary: String, snippet: String?, bodyPreferred: Bool) -> String {
        // Body-preview mode shows nothing until the snippet lands. Falling back to
        // the summary here would flash AI text on a row the user explicitly asked
        // to show raw body text, then swap it — a visible contradiction of the
        // setting for the ~150ms the fetch takes.
        if bodyPreferred { return snippet ?? "" }
        return summary.isEmpty ? (snippet ?? "") : summary
    }

    /// Whether this row still needs a snippet fetched. Body-preview mode wants one
    /// for every row; summary mode only for rows the assistant hasn't summarized —
    /// asking for the rest would re-read thousands of message files to produce text
    /// that is never displayed.
    static func needsSnippet(summary: String?, bodyPreferred: Bool) -> Bool {
        bodyPreferred || (summary?.isEmpty ?? true)
    }
}

import Foundation

/// Pure matching rule for the slash menu's search-as-you-type (design review,
/// 0.0.76: "make it searchable immediately... ideally matching synonyms as
/// well"). Kept separate from `RichTextController` so it's testable without a
/// live `NSTextView`.
enum SlashCommandFilter {
    /// `query` is the text typed after "/" (already lowercased by the caller
    /// is fine but not required — this lowercases itself). Matches when any
    /// keyword starts with the query, or the title contains it — case
    /// insensitive either way, so "/bul" hits "bullet"/"bullets" and "/sales"
    /// hits a template named "Sales Follow-up" tagged with that word.
    static func filter(_ commands: [SlashCommand], query: String) -> [SlashCommand] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return commands }
        return commands.filter { cmd in
            cmd.keywords.contains { $0.hasPrefix(q) } || cmd.title.lowercased().contains(q)
        }
    }
}

/// Pure rule for whether "/" is allowed to open the slash menu, given
/// everything already typed on the current line before it (design review,
/// 0.0.76: "protect ordinary typing — trigger at a new block or another
/// deliberate boundary so URLs and paths don't summon it"). A block boundary
/// is the true start of a line, or a line so far made of nothing but
/// whitespace — NOT merely "preceded by one space", which would still open on
/// "see notes /projectname" or "cd /usr/local" mid-sentence.
enum SlashTrigger {
    static func shouldOpen(textBefore: String) -> Bool {
        textBefore.allSatisfy { $0.isWhitespace }
    }

    /// The one mid-sentence exception (0.0.89): an emoji belongs in the middle
    /// of a line, so "/em", "/emo", "/emoj", "/emoji" typed after a space
    /// offers the emoji picker (and nothing else). Two letters minimum, so a
    /// path like "cd /etc" never flashes a menu.
    static let inlineCommand = "emoji"
    static func shouldOpenInline(textBefore: String, query: String) -> Bool {
        guard let last = textBefore.last, last.isWhitespace else { return false }
        let q = query.lowercased()
        return q.count >= 2 && inlineCommand.hasPrefix(q)
    }
}

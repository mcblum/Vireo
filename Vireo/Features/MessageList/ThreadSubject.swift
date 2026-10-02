import Foundation

/// Whether an expanded thread's child row should repeat its subject.
///
/// The parent row already establishes the conversation's subject, so a child
/// that says "Re: Hello and question" under "Hello and question" is noise
/// (owner review 2026-10-02 of a 10-message thread). A child shows its subject
/// only when it differs MATERIALLY: compared after stripping reply/forward
/// prefixes (any number, any common locale), case and runs of whitespace.
/// Pure; pinned by ThreadSubjectTests.
enum ThreadSubject {

    /// Reply/forward prefixes, including counted forms ("Re[2]:", "Re(2):")
    /// and common non-English ones (AW/WG German, SV/VS Nordic, Antw Dutch,
    /// TR/RV French/Spanish forwards, Réf). Anchored at the start and
    /// requiring the colon, so "Review: …" and "Awesome …" are untouched.
    private static let prefix = try? NSRegularExpression(
        pattern: #"^\s*(re|fwd?|aw|wg|sv|vs|antw|tr|rv|réf|ref)\s*(\[\d+\]|\(\d+\))?\s*:\s*"#,
        options: [.caseInsensitive])

    static func normalized(_ subject: String) -> String {
        var s = subject
        while let re = prefix,
              let m = re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)),
              m.range.length > 0 {
            s = (s as NSString).substring(from: m.range.upperBound)
        }
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    /// True when `subject` (a child message's) says something the thread's
    /// subject doesn't. An empty or prefix-only subject never shows.
    static func differsMaterially(_ subject: String, from threadSubject: String) -> Bool {
        let own = normalized(subject)
        guard !own.isEmpty else { return false }
        return own != normalized(threadSubject)
    }
}

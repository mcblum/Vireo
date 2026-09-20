import Foundation

/// The text on a minimized-draft pill.
///
/// Truncation happens HERE, to a character count, rather than in layout. The
/// pill used to carry `.frame(maxWidth: 260)` applied after its capsule
/// background, which made each pill a flexible box up to 260pt wide with the
/// capsule floating centred inside it. Pills whose content hit the cap and
/// pills whose content didn't ended up in different-width boxes, so the gaps
/// BETWEEN the capsules varied even though the stack's spacing never did
/// (owner, 2026-09-20). Capping the string instead lets every pill hug its own
/// content, which is the only way evenly-spaced frames read as evenly-spaced
/// pills.
enum DraftPillTitle {
    /// What an untitled draft is called. Matches the composer's own heading.
    static let untitled = "New message"

    /// Longest subject shown before the ellipsis. Roughly the width the old
    /// 260pt cap allowed at the pill's callout size — long enough for a real
    /// subject to be recognisable, short enough that three pills fit.
    static let limit = 30

    static func text(for subject: String) -> String {
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return untitled }
        guard trimmed.count > limit else { return trimmed }
        // Break on a word boundary when there's one reasonably near the end,
        // so the ellipsis doesn't land mid-word for the sake of two characters.
        let cut = trimmed.index(trimmed.startIndex, offsetBy: limit)
        let head = trimmed[..<cut]
        if let space = head.lastIndex(of: " "), head.distance(from: space, to: head.endIndex) < 8 {
            return head[..<space].trimmingCharacters(in: .whitespaces) + "\u{2026}"
        }
        return head.trimmingCharacters(in: .whitespaces) + "\u{2026}"
    }
}

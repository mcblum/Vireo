import Foundation

/// Whether a completed AI summary's headline tells the reader anything the
/// subject line didn't already (0.0.76 design review: "API performance
/// report for Tuesday, September 15 2026" beside a subject that already says
/// as much added nothing — a useful summary extracts a finding; when it
/// can't, the reader shouldn't pay a full headline row for a restated
/// subject). PURE, tested in isolation (SummaryRelevanceTests); `ReaderView`
/// only calls `isRedundant` to decide whether `summaryStrip()` renders its
/// normal headline row or the minimal "Summary" + chevron form.
enum SummaryRelevance {
    /// True when `headline` is judged to add nothing beyond `subject`, after
    /// normalizing case/punctuation/whitespace on both: they match exactly,
    /// one contains the other, or their word sets overlap heavily (≥ 80% of
    /// the smaller set's word count — the near-duplicate-phrasing case, e.g.
    /// a reordered or lightly reworded restatement). Either side empty is
    /// never redundant — there's nothing to compare against.
    static func isRedundant(headline: String, subject: String) -> Bool {
        let h = normalize(headline)
        let s = normalize(subject)
        guard !h.isEmpty, !s.isEmpty else { return false }
        if h == s { return true }
        if s.contains(h) || h.contains(s) { return true }
        return tokenOverlapRatio(h, s) >= redundancyThreshold
    }

    /// Word-overlap ratio judged "essentially the same" — deliberately high:
    /// this gates hiding real summary content, so a false positive (calling
    /// a genuinely new finding "redundant") costs more than a false negative.
    private static let redundancyThreshold = 0.8

    /// Lowercased, punctuation stripped to spaces, whitespace collapsed —
    /// so "API performance report!" and "api performance report" compare
    /// equal, and punctuation never counts as a shared "word".
    private static func normalize(_ text: String) -> String {
        let scalars = text.lowercased().unicodeScalars.map { scalar -> Character in
            (CharacterSet.alphanumerics.contains(scalar) || CharacterSet.whitespaces.contains(scalar))
                ? Character(scalar) : " "
        }
        let words = String(scalars).split(whereSeparator: { $0.isWhitespace })
        return words.joined(separator: " ")
    }

    /// Shared-word fraction of the SMALLER side's word count, so a short
    /// subject fully contained in a longer headline (or vice versa) still
    /// scores high rather than being diluted by the longer side's length.
    private static func tokenOverlapRatio(_ a: String, _ b: String) -> Double {
        let aTokens = Set(a.split(separator: " "))
        let bTokens = Set(b.split(separator: " "))
        guard !aTokens.isEmpty, !bTokens.isEmpty else { return 0 }
        let smaller = min(aTokens.count, bTokens.count)
        let overlap = aTokens.intersection(bTokens).count
        return Double(overlap) / Double(smaller)
    }
}

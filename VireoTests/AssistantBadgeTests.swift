import XCTest
@testable import Vireo

/// Tests for `AssistantBadge(_ LLMActivity)` — the verdict→badge mapping that
/// decides what (if anything) the list row shows. The distinction that bit us:
/// a spam verdict that wasn't *applied* (confirm/preview modes) must read as
/// "Review" (0.0.76 — was "Flag?"), not "Spam", and error verdicts must
/// produce no badge at all.
final class AssistantBadgeTests: XCTestCase {

    private func activity(verdict: String, applied: Bool? = nil, reason: String? = "because",
                          summary: String? = nil) -> LLMActivity {
        LLMActivity(date: Date(), from: "a@b.com", subject: "s", model: "test",
                    verdict: verdict, confidence: 0.5, category: nil, reason: reason,
                    latencyMs: 1, applied: applied, summary: summary)
    }

    func test_hamIsOK() {
        XCTAssertEqual(AssistantBadge(activity(verdict: "ham"))?.kind, .ok)
    }

    func test_trustedVerdictIsTrustedBadge() {
        XCTAssertEqual(AssistantBadge(activity(verdict: "trusted"))?.kind, .trusted)
        XCTAssertEqual(AssistantBadge(activity(verdict: "trusted"))?.display.text, "Trusted")
    }

    func test_summaryIsCarriedThrough() {
        XCTAssertEqual(AssistantBadge(activity(verdict: "ham", summary: "Lunch Saturday"))?.summary, "Lunch Saturday")
    }

    func test_summaryDefaultsToEmptyString() {
        XCTAssertEqual(AssistantBadge(activity(verdict: "ham"))?.summary, "")
    }

    func test_appliedSpamIsSpam() {
        XCTAssertEqual(AssistantBadge(activity(verdict: "spam", applied: true))?.kind, .spam)
    }

    func test_unappliedSpamIsWouldFlag() {
        XCTAssertEqual(AssistantBadge(activity(verdict: "spam", applied: false))?.kind, .wouldFlag)
    }

    func test_spamWithNilAppliedIsWouldFlag() {
        // Preview/confirm modes never set `applied`; that must read as "Review", not "Spam".
        XCTAssertEqual(AssistantBadge(activity(verdict: "spam", applied: nil))?.kind, .wouldFlag)
    }

    func test_summaryVerdictShowsSubtleSparklesPill() {
        // Symptom-4 follow-up: summarized-but-unclassified mail is no longer pill-less
        // (which made 99 processed messages look untouched) — it gets a subtle sparkles
        // pill, distinct from the message's OWN error/verdict pills.
        let badge = AssistantBadge(activity(verdict: "summary"))
        XCTAssertEqual(badge?.kind, .summarized)
        XCTAssertEqual(badge?.symbol, "sparkles")
        XCTAssertEqual(badge?.display.text, "Summary")
    }

    func test_bodyPreviewSnippetHasNoPill() {
        // A body-preview snippet (Appearance ▸ body mode) is the message's own opening
        // text, NOT an AI summary — it must render no pill and no glyph.
        let badge = AssistantBadge(snippet: "The opening line of the email…")
        XCTAssertEqual(badge.kind, .summaryOnly)
        XCTAssertNil(badge.symbol)
        XCTAssertEqual(badge.display.text, "")
    }

    func test_hiddenBadgesKeepTheSummaryLine() {
        // Appearance ▸ "Assistant badges" off: rebuildVerdicts re-wraps each
        // verdict badge as a snippet badge — the pill goes, the row's summary
        // line stays. Pin that re-wrap's shape.
        let full = AssistantBadge(activity(verdict: "spam", summary: "Wire transfer scam"))!
        let stripped = AssistantBadge(snippet: full.summary)
        XCTAssertEqual(stripped.kind, .summaryOnly)          // renders no pill
        XCTAssertEqual(stripped.summary, "Wire transfer scam") // keeps the line
    }

    func test_errorVerdictIsErrorBadge() {
        // A reachable-but-unparseable verdict shows the grey "Error" badge (+ Retry).
        XCTAssertEqual(AssistantBadge(activity(verdict: "error"))?.kind, .error)
        XCTAssertEqual(AssistantBadge(activity(verdict: "error"))?.display.text, "Error")
    }

    func test_unknownVerdictProducesNoBadge() {
        XCTAssertNil(AssistantBadge(activity(verdict: "wat")))
    }

    func test_allowlistedSenderSupersedesLoggedVerdict() {
        // A sender on the live allowlist shows "Trusted" no matter what was logged —
        // this is what keeps the list row in agreement with the activity pane after
        // the user hits "Not Spam" (which trusts the sender but re-logs a ham verdict).
        for verdict in ["ham", "spam", "error"] {
            XCTAssertEqual(AssistantBadge(activity(verdict: verdict), isTrusted: true)?.kind, .trusted,
                           "verdict '\(verdict)' should badge as Trusted for an allowlisted sender")
        }
        XCTAssertEqual(AssistantBadge(activity(verdict: "ham"), isTrusted: true)?.display.text, "Trusted")
    }

    func test_untrustedSenderKeepsLoggedVerdict() {
        XCTAssertEqual(AssistantBadge(activity(verdict: "ham"), isTrusted: false)?.kind, .ok)
    }

    func test_reasonIsCarriedThrough() {
        XCTAssertEqual(AssistantBadge(activity(verdict: "ham", reason: "subscribed"))?.reason, "subscribed")
    }

    func test_nilReasonBecomesEmptyString() {
        XCTAssertEqual(AssistantBadge(activity(verdict: "ham", reason: nil))?.reason, "")
    }

    func test_displayTextMatchesKind() {
        XCTAssertEqual(AssistantBadge(activity(verdict: "spam", applied: true))?.display.text, "Spam")
        XCTAssertEqual(AssistantBadge(activity(verdict: "spam", applied: false))?.display.text, "Review")
        XCTAssertEqual(AssistantBadge(activity(verdict: "ham"))?.display.text, "OK")
    }

    // MARK: - Row precedence (AssistantBadge.forRow)

    /// The design rule for the live states, pinned: show a mark only while it is
    /// LIVE or ACTIONABLE. Done and skipped render nothing — success is signalled
    /// by the summary line appearing, and mail past the backlog cap is skipped
    /// forever, so a permanent dot on most of a large mailbox would be noise.
    func test_forRow_doneShowsItsVerdictNotAStatusMark() {
        let badge = AssistantBadge.forRow(entry: activity(verdict: "ham", summary: "Lunch Saturday"),
                                          isTrusted: false, line: "Lunch Saturday",
                                          isQueued: false, isWorking: false, badgesHidden: false)
        XCTAssertEqual(badge?.kind, .ok)
    }

    func test_forRow_neverScannedShowsNoMark() {
        // No entry, no live state: the snippet line alone, no pill. This is the
        // backlog-capped majority of a real mailbox.
        let badge = AssistantBadge.forRow(entry: nil, isTrusted: false, line: "Your package shipped",
                                          isQueued: false, isWorking: false, badgesHidden: false)
        XCTAssertEqual(badge?.kind, .summaryOnly)
        XCTAssertFalse(badge?.hasMark ?? true)
        XCTAssertEqual(badge?.summary, "Your package shipped")
    }

    // MARK: forRow — the Flock glyph that leads the summary line

    func test_forRow_flockGlyphWhenFlocksOnAndKindNestable() {
        var a = activity(verdict: "ham", summary: "Order total $42")
        a.kind = "receipt"
        let badge = AssistantBadge.forRow(entry: a, isTrusted: false, line: "Order total $42",
                                          isQueued: false, isWorking: false, badgesHidden: false,
                                          flocksEnabled: true)
        XCTAssertEqual(badge?.flockKind, .receipt)
    }

    func test_forRow_noFlockGlyphWhenFlocksOff() {
        var a = activity(verdict: "ham", summary: "x")
        a.kind = "receipt"
        let badge = AssistantBadge.forRow(entry: a, isTrusted: false, line: "x",
                                          isQueued: false, isWorking: false, badgesHidden: false,
                                          flocksEnabled: false)
        XCTAssertNil(badge?.flockKind)
    }

    func test_forRow_noFlockGlyphForOtherOrMissingKind() {
        var withOther = activity(verdict: "ham", summary: "x")
        withOther.kind = "other"   // non-nestable → no glyph
        XCTAssertNil(AssistantBadge.forRow(entry: withOther, isTrusted: false, line: "x",
                                           isQueued: false, isWorking: false, badgesHidden: false,
                                           flocksEnabled: true)?.flockKind)
        // No kind at all → no glyph.
        XCTAssertNil(AssistantBadge.forRow(entry: activity(verdict: "ham", summary: "x"),
                                           isTrusted: false, line: "x",
                                           isQueued: false, isWorking: false, badgesHidden: false,
                                           flocksEnabled: true)?.flockKind)
    }

    func test_forRow_queuedShowsTheWaitingDot() {
        let badge = AssistantBadge.forRow(entry: nil, isTrusted: false, line: "Your package shipped",
                                          isQueued: true, isWorking: false, badgesHidden: false)
        XCTAssertEqual(badge?.kind, .queued)
        XCTAssertTrue(badge?.hasMark ?? false)
        XCTAssertNil(badge?.symbol)                       // drawn as a dot, not a glyph
        XCTAssertEqual(badge?.summary, "Your package shipped")   // the line is unaffected
    }

    func test_forRow_workingShowsThePulsingSparkles() {
        let badge = AssistantBadge.forRow(entry: nil, isTrusted: false, line: "",
                                          isQueued: false, isWorking: true, badgesHidden: false)
        XCTAssertEqual(badge?.kind, .working)
        XCTAssertEqual(badge?.symbol, "sparkles")   // same mark a summarized row settles into
    }

    /// A row with no preview line yet still gets its live mark — "there is always
    /// something there" is the whole point of the dot.
    func test_forRow_liveStateSurvivesAnEmptyPreviewLine() {
        let queued = AssistantBadge.forRow(entry: nil, isTrusted: false, line: "",
                                           isQueued: true, isWorking: false, badgesHidden: false)
        XCTAssertEqual(queued?.kind, .queued)
        XCTAssertTrue(queued?.hasMark ?? false)
    }

    func test_forRow_workingOutranksQueued() {
        // Defensive: the two sets are kept disjoint by beginProcessing, but if they
        // ever overlap, in-flight is the more specific truth.
        let badge = AssistantBadge.forRow(entry: nil, isTrusted: false, line: "",
                                          isQueued: true, isWorking: true, badgesHidden: false)
        XCTAssertEqual(badge?.kind, .working)
    }

    /// Re-summarizing an already-classified message: the live mark takes over for
    /// as long as the call lasts, then the verdict pill comes back on its own.
    func test_forRow_liveStateOutranksASettledVerdict() {
        let entry = activity(verdict: "spam", applied: true, summary: "Wire transfer scam")
        let working = AssistantBadge.forRow(entry: entry, isTrusted: false, line: "Wire transfer scam",
                                            isQueued: false, isWorking: true, badgesHidden: false)
        XCTAssertEqual(working?.kind, .working)
        let settled = AssistantBadge.forRow(entry: entry, isTrusted: false, line: "Wire transfer scam",
                                            isQueued: false, isWorking: false, badgesHidden: false)
        XCTAssertEqual(settled?.kind, .spam)
    }

    /// Appearance ▸ "Assistant badges" off hides the LIVE marks too — a queue dot
    /// is an assistant badge like any other.
    func test_forRow_badgesHiddenSuppressesTheLiveMarks() {
        for (queued, working) in [(true, false), (false, true)] {
            let badge = AssistantBadge.forRow(entry: nil, isTrusted: false, line: "Opening text",
                                              isQueued: queued, isWorking: working, badgesHidden: true)
            XCTAssertEqual(badge?.kind, .summaryOnly)
            XCTAssertEqual(badge?.summary, "Opening text", "the preview line must survive")
        }
    }

    func test_forRow_badgesHiddenKeepsTheLineButDropsTheVerdictPill() {
        let badge = AssistantBadge.forRow(entry: activity(verdict: "spam", applied: true,
                                                          summary: "Wire transfer scam"),
                                          isTrusted: false, line: "Wire transfer scam",
                                          isQueued: false, isWorking: false, badgesHidden: true)
        XCTAssertEqual(badge?.kind, .summaryOnly)
        XCTAssertEqual(badge?.summary, "Wire transfer scam")
    }

    /// Nothing to say and nothing to show → no map entry at all, so the row draws
    /// neither a mark nor an empty line.
    func test_forRow_nothingKnownProducesNoBadge() {
        XCTAssertNil(AssistantBadge.forRow(entry: nil, isTrusted: false, line: "",
                                           isQueued: false, isWorking: false, badgesHidden: false))
        XCTAssertNil(AssistantBadge.forRow(entry: nil, isTrusted: false, line: "",
                                           isQueued: false, isWorking: false, badgesHidden: true))
    }

    func test_forRow_trustedSenderStillSupersedes() {
        let badge = AssistantBadge.forRow(entry: activity(verdict: "spam", applied: true),
                                          isTrusted: true, line: "x",
                                          isQueued: false, isWorking: false, badgesHidden: false)
        XCTAssertEqual(badge?.kind, .trusted)
    }

    /// The fallback line replaces whatever the entry carried — `forRow` takes the
    /// already-resolved line (see ListPreviewResolver) rather than re-deriving it.
    func test_forRow_usesTheResolvedLineNotTheEntrysSummary() {
        let badge = AssistantBadge.forRow(entry: activity(verdict: "ham", summary: "stale"),
                                          isTrusted: false, line: "resolved",
                                          isQueued: false, isWorking: false, badgesHidden: false)
        XCTAssertEqual(badge?.summary, "resolved")
    }

    // MARK: - Activity-feed VerdictKind (the switch that painted summaries as "Error")

    /// The regression: `"summary"` had no case in the Assistant Activity view, so it
    /// fell through to `default` → grey "Error" + a Retry chip. With ~80% of a real
    /// store being summary-only entries, the whole feed read as "all errors".
    func test_summaryVerdictIsNotError() {
        let kind = VerdictKind.from(verdict: "summary", applied: nil, trusted: false)
        XCTAssertEqual(kind, .summary)
        XCTAssertNotEqual(kind, .error)
        XCTAssertEqual(kind.badge.label, "Summary")
    }

    func test_verdictKind_ham_spam_error() {
        XCTAssertEqual(VerdictKind.from(verdict: "ham", applied: nil, trusted: false), .ok)
        XCTAssertEqual(VerdictKind.from(verdict: "spam", applied: true, trusted: false), .spam)
        XCTAssertEqual(VerdictKind.from(verdict: "spam", applied: false, trusted: false), .wouldFlag)
        XCTAssertEqual(VerdictKind.from(verdict: "spam", applied: nil, trusted: false), .wouldFlag)
        XCTAssertEqual(VerdictKind.from(verdict: "error", applied: nil, trusted: false), .error)
    }

    func test_verdictKind_trustedSupersedes() {
        // Live-allowlist sender, or an entry recorded as "trusted", is never spam/error.
        XCTAssertEqual(VerdictKind.from(verdict: "trusted", applied: nil, trusted: false), .trusted)
        for v in ["ham", "spam", "error", "summary"] {
            XCTAssertEqual(VerdictKind.from(verdict: v, applied: true, trusted: true), .trusted,
                           "verdict '\(v)' should read as Trusted for an allowlisted sender")
        }
    }

    /// A genuinely-unknown verdict still surfaces as an error (intended — only the
    /// KNOWN informational verdict "summary" was being misclassified).
    func test_verdictKind_unknownStaysError() {
        XCTAssertEqual(VerdictKind.from(verdict: "wat", applied: nil, trusted: false), .error)
    }

    func test_verdictKind_badgeLabels() {
        XCTAssertEqual(VerdictKind.ok.badge.label, "OK")
        XCTAssertEqual(VerdictKind.spam.badge.label, "Spam")
        XCTAssertEqual(VerdictKind.wouldFlag.badge.label, "Review")
        XCTAssertEqual(VerdictKind.trusted.badge.label, "Trusted")
        XCTAssertEqual(VerdictKind.error.badge.label, "Error")
    }
}

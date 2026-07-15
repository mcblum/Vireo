import XCTest
@testable import Vireo

/// Tests for `AssistantBadge(_ LLMActivity)` — the verdict→badge mapping that
/// decides what (if anything) the list row shows. The distinction that bit us:
/// a spam verdict that wasn't *applied* (confirm/preview modes) must read as
/// "Flag?", not "Spam", and error verdicts must produce no badge at all.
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
        // Preview/confirm modes never set `applied`; that must read as "Flag?", not "Spam".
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
        XCTAssertEqual(AssistantBadge(activity(verdict: "spam", applied: false))?.display.text, "Flag?")
        XCTAssertEqual(AssistantBadge(activity(verdict: "ham"))?.display.text, "OK")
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
        XCTAssertEqual(VerdictKind.wouldFlag.badge.label, "Would flag")
        XCTAssertEqual(VerdictKind.trusted.badge.label, "Trusted")
        XCTAssertEqual(VerdictKind.error.badge.label, "Error")
    }
}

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
}

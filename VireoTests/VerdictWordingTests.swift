import XCTest
@testable import Vireo

/// Tests for `VerdictWording` and `SenderMismatchEvidence` — the evidence-first
/// phrasing that replaced "Assistant flagged this as spam" (design pass 0.0.76).
/// The rule under test: headlines are hedged, never conclusive, and the
/// supporting line states what was actually observed (the domains involved)
/// rather than restating the model's verdict as fact.
final class VerdictWordingTests: XCTestCase {

    // MARK: - SenderMismatchEvidence

    func test_detectsMismatchFromDisplayNameDomain() {
        // The reviewer's own example shape: a claimed brand domain in the
        // display name, a different real sending domain in the address.
        let evidence = SenderMismatchEvidence.detect(
            from: "Acme Billing acme.com <billing@mailer-xyz.net>", reason: nil)
        XCTAssertEqual(evidence?.claimedDomain, "acme.com")
        XCTAssertEqual(evidence?.actualDomain, "mailer-xyz.net")
        XCTAssertEqual(evidence?.description, "Display name says acme.com; message is from mailer-xyz.net.")
    }

    func test_detectsMismatchFromModelReasonWhenDisplayNameHasNoDomain() {
        // A plain display name ("PayPal Security") carries no domain-like
        // token — fall back to a domain the model's own reason names.
        let evidence = SenderMismatchEvidence.detect(
            from: "PayPal Security <secure@totally-legit-paypal.ru>",
            reason: "Sender domain does not match paypal.com, the claimed company.")
        XCTAssertEqual(evidence?.claimedDomain, "paypal.com")
        XCTAssertEqual(evidence?.actualDomain, "totally-legit-paypal.ru")
    }

    func test_noMismatchWhenOnlyOneDomainIsKnown() {
        // No display-name domain, no domain mentioned in the reason — nothing
        // to contrast, so no mismatch claim.
        XCTAssertNil(SenderMismatchEvidence.detect(
            from: "Jane Doe <jane@example.com>", reason: "Urgent tone, asks for gift cards."))
    }

    func test_noMismatchWhenTheOnlyDomainMentionedIsTheRealOne() {
        // The reason restates the real domain (e.g. "domain example.com
        // matches") — that's not a second, contrasting domain.
        XCTAssertNil(SenderMismatchEvidence.detect(
            from: "Jane Doe <jane@example.com>", reason: "Sender domain example.com matches the signature."))
    }

    func test_subdomainOfTheRealDomainIsNotAMismatch() {
        XCTAssertNil(SenderMismatchEvidence.detect(
            from: "Notices <notices@mail.example.com>", reason: "See example.com for details."))
    }

    func test_noAddressMeansNoEvidence() {
        XCTAssertNil(SenderMismatchEvidence.detect(from: "not an address", reason: "paypal.com mismatch"))
    }

    // MARK: - VerdictWording.title

    func test_titleIsHedgedWhenMismatchDetected() {
        let title = VerdictWording.title(for: .wouldFlag,
                                         from: "Acme Billing acme.com <billing@mailer-xyz.net>",
                                         reason: nil)
        XCTAssertEqual(title, "Possible sender mismatch")
    }

    func test_titleFallsBackToGenericHedgeWithAReasonButNoMismatch() {
        let title = VerdictWording.title(for: .wouldFlag, from: "Jane Doe <jane@example.com>",
                                         reason: "Urgent tone, asks for gift cards.")
        XCTAssertEqual(title, "Assistant thinks this may be spam")
    }

    func test_titleIsUnknownSenderWithNoReasonAtAll() {
        let title = VerdictWording.title(for: .wouldFlag, from: "jane@example.com", reason: nil)
        XCTAssertEqual(title, "Unknown sender")
    }

    func test_titleNeverSaysDefinitivelySpam() {
        for reason in [nil, "", "Urgent tone."] {
            let title = VerdictWording.title(for: .wouldFlag, from: "a@b.com", reason: reason)
            XCTAssertFalse(title.lowercased().contains("this is spam"))
            XCTAssertFalse(title == "Assistant flagged this as spam")
        }
    }

    func test_titleForRoutineKinds() {
        XCTAssertEqual(VerdictWording.title(for: .trusted, from: "a@b.com", reason: nil), "Trusted sender")
        XCTAssertEqual(VerdictWording.title(for: .ok, from: "a@b.com", reason: nil), "Looks fine")
    }

    // MARK: - VerdictWording.evidence

    func test_evidenceIsTheMismatchDescriptionWhenDetected() {
        let evidence = VerdictWording.evidence(for: .wouldFlag,
                                               from: "Acme Billing acme.com <billing@mailer-xyz.net>",
                                               reason: nil)
        XCTAssertEqual(evidence, "Display name says acme.com; message is from mailer-xyz.net.")
    }

    func test_evidenceFallsBackToTheReason() {
        let evidence = VerdictWording.evidence(for: .wouldFlag, from: "jane@example.com",
                                               reason: "Urgent tone, asks for gift cards.")
        XCTAssertEqual(evidence, "Urgent tone, asks for gift cards.")
    }

    func test_evidenceIsNilWithNothingToShow() {
        XCTAssertNil(VerdictWording.evidence(for: .wouldFlag, from: "jane@example.com", reason: nil))
        XCTAssertNil(VerdictWording.evidence(for: .wouldFlag, from: "jane@example.com", reason: "   "))
    }

    func test_evidencePassesThroughTheReasonForNonSpamKinds() {
        XCTAssertEqual(VerdictWording.evidence(for: .ok, from: "a@b.com", reason: "subscribed"), "subscribed")
        XCTAssertNil(VerdictWording.evidence(for: .trusted, from: "a@b.com", reason: nil))
    }

    // MARK: - VerdictWording.explanation / detailLabel

    func test_everyKindHasANonEmptyExplanation() {
        for kind: VerdictKind in [.ok, .trusted, .wouldFlag, .spam, .summary, .abstain, .error] {
            XCTAssertFalse(VerdictWording.explanation(for: kind).isEmpty, "\(kind) needs an explanation")
        }
    }

    func test_detailLabelSpellsOutTrustedAndOK() {
        XCTAssertEqual(VerdictWording.detailLabel(for: .trusted), "Trusted sender (on your allowlist)")
        XCTAssertEqual(VerdictWording.detailLabel(for: .ok), "Assistant: looks fine")
    }

    func test_detailLabelFallsBackToTheShortBadgeLabelForOtherKinds() {
        XCTAssertEqual(VerdictWording.detailLabel(for: .spam), VerdictKind.spam.badge.label)
        XCTAssertEqual(VerdictWording.detailLabel(for: .error), VerdictKind.error.badge.label)
    }

    /// 0.0.76 — the list pill's short form is "Review" ("Flag?" didn't say
    /// what it was asking for); this surface has room to spell out why.
    /// wouldFlag deliberately does NOT fall back to the short badge label —
    /// it gets its own spelled-out sentence, distinct from Review/Spam/Error.
    func test_detailLabelSpellsOutWouldFlag() {
        XCTAssertEqual(VerdictWording.detailLabel(for: .wouldFlag),
                       "Needs review — assistant thinks this may be spam")
        XCTAssertNotEqual(VerdictWording.detailLabel(for: .wouldFlag), VerdictKind.wouldFlag.badge.label)
    }

    // MARK: - AssistantBadge.Kind ↔ VerdictKind bridge

    func test_badgeKindBridgesToMatchingVerdictKind() {
        XCTAssertEqual(AssistantBadge.Kind.ok.verdictKind, .ok)
        XCTAssertEqual(AssistantBadge.Kind.trusted.verdictKind, .trusted)
        XCTAssertEqual(AssistantBadge.Kind.wouldFlag.verdictKind, .wouldFlag)
        XCTAssertEqual(AssistantBadge.Kind.spam.verdictKind, .spam)
        XCTAssertEqual(AssistantBadge.Kind.error.verdictKind, .error)
        XCTAssertEqual(AssistantBadge.Kind.summarized.verdictKind, .summary)
    }

    func test_nonVerdictBadgeKindsBridgeToNil() {
        XCTAssertNil(AssistantBadge.Kind.summaryOnly.verdictKind)
        XCTAssertNil(AssistantBadge.Kind.queued.verdictKind)
        XCTAssertNil(AssistantBadge.Kind.working.verdictKind)
    }
}

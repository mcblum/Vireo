import XCTest
import AppKit
@testable import Vireo

/// Tests for `MailKind` — the closed Flock taxonomy, its legacy normalizer (the
/// one-time backlog migration folds ~259 free-text strings through it), and the
/// boundary validation that keeps a misbehaving model from minting a junk tag.
final class MailKindTests: XCTestCase {

    // MARK: normalize — the legacy alias map folds families to one kind

    func test_normalize_foldsReceiptFamily() {
        for s in ["transactional", "transaction", "invoice", "receipt", "order confirmation",
                  "order", "payment", "billing", "renewal", "shipping", "finance"] {
            XCTAssertEqual(MailKind.normalize(s), .receipt, "expected \(s) → receipt")
        }
    }

    func test_normalize_foldsNewsletterFamily() {
        for s in ["newsletter", "newsletters", "legitimate newsletter", "recipe", "educational"] {
            XCTAssertEqual(MailKind.normalize(s), .newsletter, "expected \(s) → newsletter")
        }
    }

    func test_normalize_foldsPromotionFamily() {
        for s in ["marketing", "promotional", "promotional email", "promo", "promotion", "sale", "survey"] {
            XCTAssertEqual(MailKind.normalize(s), .promotion, "expected \(s) → promotion")
        }
    }

    func test_normalize_foldsRemainingKinds() {
        XCTAssertEqual(MailKind.normalize("security alert"), .security)
        XCTAssertEqual(MailKind.normalize("password"), .security)
        XCTAssertEqual(MailKind.normalize("personal"), .personal)
        XCTAssertEqual(MailKind.normalize("business"), .personal)
        XCTAssertEqual(MailKind.normalize("scheduling"), .calendar)
        XCTAssertEqual(MailKind.normalize("event invitation"), .calendar)
        XCTAssertEqual(MailKind.normalize("travel"), .travel)
        XCTAssertEqual(MailKind.normalize("notification"), .notification)
        XCTAssertEqual(MailKind.normalize("system alert"), .notification)
    }

    func test_normalize_isCaseAndWhitespaceInsensitive() {
        XCTAssertEqual(MailKind.normalize("Legitimate Newsletter"), .newsletter)
        XCTAssertEqual(MailKind.normalize("  Marketing "), .promotion)
        XCTAssertEqual(MailKind.normalize("INVOICE"), .receipt)
    }

    // MARK: normalize — spam-reasons and verdict words are NOT kinds

    func test_normalize_spamReasonsReturnNil() {
        for s in ["unsolicited bulk", "unsolicited bulk/marketing", "unsolicited marketing",
                  "phishing", "advance-fee", "scam", "spam", "solicitation", "sextortion",
                  "sender rule", "short label", "", "  "] {
            XCTAssertNil(MailKind.normalize(s), "expected \(s) → nil (spam-reason, not a kind)")
        }
    }

    func test_normalize_bareVerdictWordsReturnNil() {
        for s in ["legitimate", "legit", "not spam", "ham", "safe", "clean"] {
            XCTAssertNil(MailKind.normalize(s), "expected \(s) → nil (verdict, not a kind)")
        }
    }

    /// Topic labels (not kinds) are deliberately left un-flocked rather than
    /// mis-sorted — this locks the "one axis: kind, never topic" decision.
    func test_normalize_topicLabelsReturnNil() {
        for s in ["work", "medical", "school"] {
            XCTAssertNil(MailKind.normalize(s), "expected topic \(s) → nil (a topic is not a kind)")
        }
    }

    // MARK: fromModel — boundary validation of live model output

    func test_fromModel_acceptsExactSlugs() {
        for k in MailKind.allCases {
            XCTAssertEqual(MailKind.fromModel(k.rawValue), k)
        }
    }

    func test_fromModel_offListDegradesToOther() {
        for s in ["banana", "", "   ", "???"] {
            XCTAssertEqual(MailKind.fromModel(s), .other, "expected off-list \(s) → other")
        }
        XCTAssertEqual(MailKind.fromModel(nil), .other)
    }

    /// A model that echoes a spam-reason on the (non-spam) kind field must never
    /// mint a `kind/*` tag from it — it degrades to `.other` (which is non-nestable).
    func test_fromModel_spamReasonDegradesToOther() {
        XCTAssertEqual(MailKind.fromModel("phishing"), .other)
        XCTAssertEqual(MailKind.fromModel("unsolicited bulk"), .other)
    }

    /// A legacy free-text label handed back live still folds correctly.
    func test_fromModel_foldsLegacyLabel() {
        XCTAssertEqual(MailKind.fromModel("invoice"), .receipt)
    }

    // MARK: Flocks & shape

    func test_flocks_areTheEightNestableKindsInOrder() {
        XCTAssertEqual(MailKind.flocks, [.personal, .calendar, .security, .receipt,
                                         .travel, .newsletter, .promotion, .notification])
        XCTAssertFalse(MailKind.flocks.contains(.other))
        XCTAssertTrue(MailKind.flocks.allSatisfy { $0.nestable })
    }

    func test_other_isNotNestable() {
        XCTAssertFalse(MailKind.other.nestable)
    }

    func test_schemaValues_containAllNineCases() {
        XCTAssertEqual(Set(MailKind.schemaValues), Set(MailKind.allCases.map(\.rawValue)))
        XCTAssertEqual(MailKind.schemaValues.count, 9)
    }

    func test_tag_isKindSlashSlug() {
        XCTAssertEqual(MailKind.receipt.tag, "kind/receipt")
        XCTAssertEqual(MailKind.personal.tag, "kind/personal")
    }

    /// Every nest icon must resolve as a real SF Symbol — an invalid name renders
    /// as a silent blank cell in the sidebar (the NestStyle invariant).
    func test_everyIconResolvesAsSFSymbol() {
        for k in MailKind.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: k.icon, accessibilityDescription: nil),
                            "\(k).icon = \(k.icon) is not a valid SF Symbol")
        }
    }

    // MARK: securityKind — deterministic, guardrail-proof auth detection

    func test_securityKind_detectsAuthMail() {
        let cases = [
            ("Security alert", "A new sign-in to your Google Account on a Windows device."),
            ("Your verification code is 481920", "Enter this code to continue."),
            ("Please verify your device", "We noticed a sign-in from a new device. Verify it was you."),
            ("Reset your password", "We received a request to reset your password."),
            ("Your one-time passcode", "Your OTP is 772041. Valid for 5 minutes."),
        ]
        for (subj, body) in cases {
            XCTAssertEqual(MailKind.securityKind(subject: subj, body: body), .security,
                           "expected .security for: \(subj)")
        }
    }

    /// Precision guard: promo codes, order/receipt confirmations, and travel PNRs
    /// ("confirmation code"/"reservation confirmed") must NOT read as security.
    func test_securityKind_ignoresNonAuthMail() {
        let cases = [
            ("Your exclusive 20% off code inside", "Use code GLOW20 at checkout."),
            ("Order #BB-5521 confirmed", "Thanks for your order! Order total: $42.00."),
            ("Your reservation is confirmed", "Confirmation #M8841. Check-in Aug 12."),
            ("This week in startups", "A roundup of the biggest moves in tech."),
        ]
        for (subj, body) in cases {
            XCTAssertNil(MailKind.securityKind(subject: subj, body: body),
                         "expected nil (not security) for: \(subj)")
        }
    }

    /// Flock sidebar tints come from the app's own NestStyle palette (owner
    /// correction 2026-08-06 — 0.0.59 shipped raw system colors that matched
    /// nothing users could pick). Every key must resolve, or a typo silently
    /// renders the default grey; and Notification/other stay deliberately
    /// neutral (nil).
    func test_nestColorKeys_resolveInNestStylePalette() {
        let valid = Set(NestStyle.palette.map(\.key))
        for kind in MailKind.allCases {
            guard let key = kind.nestColorKey else {
                XCTAssertTrue([.notification, .other].contains(kind),
                              "\(kind) is uncolored — only Notification/other may be neutral")
                continue
            }
            XCTAssertTrue(valid.contains(key),
                          "\(kind)'s color key “\(key)” is not in NestStyle.palette")
            XCTAssertNotNil(kind.nestColor, "\(kind)'s key must resolve to a Color")
        }
        XCTAssertEqual(Set(MailKind.flocks.compactMap(\.nestColorKey)).count,
                       MailKind.flocks.compactMap(\.nestColorKey).count,
                       "no two flocks share a tint — each color stays an identity anchor")
    }
}

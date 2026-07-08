import XCTest
@testable import Vireo

/// The header heuristics behind `is:human`. Each case is a real bulk-mail
/// pattern (RFC list headers, ESP fingerprints, no-reply senders) or a real
/// human message shape that must stay human.
final class SenderScreenerTests: XCTestCase {

    /// A plain person-to-person header set — the baseline that must be human.
    private func humanHeaders(_ extra: [String: String] = [:]) -> [String: String] {
        var h = [
            "from": "Jane Doe <jane@family.example>",
            "to": "matt@mattblum.com",
            "subject": "dinner on friday?",
            "date": "Thu, 2 Jul 2026 10:00:00 -0400",
            "message-id": "<abc@family.example>",
        ]
        for (k, v) in extra { h[k] = v }
        return h
    }

    // MARK: human mail stays human

    func test_plainPersonalMail_isHuman() {
        XCTAssertNil(SenderScreener.automatedReason(headers: humanHeaders()))
    }

    func test_autoSubmittedNo_isHuman() {
        // RFC 3834: "no" explicitly means a human sent it.
        XCTAssertNil(SenderScreener.automatedReason(headers: humanHeaders(["auto-submitted": "no"])))
    }

    func test_supportAndInfoAddresses_stayHuman() {
        // Often a real person at a small company — headers must decide, not the name.
        XCTAssertNil(SenderScreener.automatedReason(headers: humanHeaders(["from": "support@tinyshop.example"])))
        XCTAssertNil(SenderScreener.automatedReason(headers: humanHeaders(["from": "info@tinyshop.example"])))
        XCTAssertNil(SenderScreener.automatedReason(headers: humanHeaders(["from": "billing@tinyshop.example"])))
    }

    // MARK: list / bulk headers

    func test_listId_isAutomated() {
        XCTAssertNotNil(SenderScreener.automatedReason(headers: humanHeaders(["list-id": "Dev list <dev.lists.example>"])))
    }

    func test_listUnsubscribe_isAutomated() {
        XCTAssertNotNil(SenderScreener.automatedReason(headers: humanHeaders(["list-unsubscribe": "<https://x.example/u>"])))
    }

    func test_precedenceBulk_isAutomated() {
        XCTAssertNotNil(SenderScreener.automatedReason(headers: humanHeaders(["precedence": "bulk"])))
        XCTAssertNotNil(SenderScreener.automatedReason(headers: humanHeaders(["precedence": "list"])))
    }

    func test_autoSubmittedGenerated_isAutomated() {
        XCTAssertNotNil(SenderScreener.automatedReason(headers: humanHeaders(["auto-submitted": "auto-generated"])))
        XCTAssertNotNil(SenderScreener.automatedReason(headers: humanHeaders(["auto-submitted": "auto-replied"])))
    }

    func test_feedbackID_isAutomated() {
        // Gmail requires Feedback-ID of bulk senders — a strong machinery marker.
        XCTAssertNotNil(SenderScreener.automatedReason(headers: humanHeaders(["feedback-id": "a:b:c:sendgrid"])))
    }

    // MARK: ESP fingerprints

    func test_espHeaders_areAutomated() {
        for key in ["x-mailgun-sid", "x-sg-eid", "x-mailchimp-id", "x-ses-outgoing", "x-postmark-tag", "x-campaignid"] {
            XCTAssertNotNil(SenderScreener.automatedReason(headers: humanHeaders([key: "x"])),
                            "expected \(key) to read as automated")
        }
    }

    // MARK: no-reply-style senders

    func test_noreplyLocalparts_areAutomated() {
        for from in ["noreply@shop.example", "No-Reply <no-reply@x.example>",
                     "donotreply@bank.example", "notifications@github.com",
                     "MAILER-DAEMON@mx.example", "newsletter@paper.example",
                     "bounce-123-abc@mta.example", "noreply+receipts@app.example"] {
            XCTAssertNotNil(SenderScreener.automatedReason(headers: humanHeaders(["from": from])),
                            "expected \(from) to read as automated")
        }
    }

    func test_localpartMatch_isWholeOrPrefix_notSubstring() {
        // "anews@" / "janet-notify-me" style near-misses must stay human.
        XCTAssertNil(SenderScreener.automatedLocalpartHit("anews@x.example"))
        XCTAssertNil(SenderScreener.automatedLocalpartHit("renotify@x.example"))
        XCTAssertNotNil(SenderScreener.automatedLocalpartHit("news@x.example"))
    }

    // MARK: campaign trackers + bulk subdomains (real misses from Matt's mailbox)

    func test_campaignHeaderAnywhere_isAutomated() {
        // Listrak stamps X-RPCampaign with no List-Unsubscribe at all.
        XCTAssertNotNil(SenderScreener.automatedReason(headers: humanHeaders(["x-rpcampaign": "esp837"])))
    }

    func test_bulkSubdomains_areAutomated() {
        for from in ["quickbooks@notification.intuit.com", "sketchup@email.trimble.com",
                     "hello@emails.tilebar.com"] {
            XCTAssertNotNil(SenderScreener.automatedReason(headers: humanHeaders(["from": from])),
                            "expected \(from) to read as automated")
        }
    }

    func test_noreplyAnywhereInLocalpart_isAutomated() {
        // Google Drive shares come from drive-shares-dm-noreply@google.com.
        XCTAssertNotNil(SenderScreener.automatedLocalpartHit("drive-shares-dm-noreply@google.com"))
    }

    func test_msfbl_andOrdersSubdomain_areAutomated() {
        // Real misses: Chewy stamps X-MSFBL (SparkPost FBL); Apple sends from orders.apple.com.
        XCTAssertNotNil(SenderScreener.automatedReason(headers: humanHeaders(["x-msfbl": "abc"])))
        XCTAssertNotNil(SenderScreener.automatedReason(headers: humanHeaders(["from": "your_order_US@orders.apple.com"])))
    }

    func test_twoLabelDomains_neverMatchSubdomainRule() {
        // someone@mail.com / person@news.example are real mail hosts, not bulk infra.
        XCTAssertNil(SenderScreener.bulkSubdomainHit("someone@mail.com"))
        XCTAssertNil(SenderScreener.bulkSubdomainHit("person@news.example"))
        XCTAssertNotNil(SenderScreener.bulkSubdomainHit("x@email.trimble.com"))
    }
}

/// The stranger re-screen rate limit (AppState.shouldRescreenStrangers):
/// a correspondent-set change re-screens ~10k messages, so it runs at most
/// once per window — deferred, never dropped.
final class StrangerRescreenGateTests: XCTestCase {
    func test_firstEverRescreen_runs() {
        XCTAssertTrue(AppState.shouldRescreenStrangers(last: nil))
    }

    func test_insideWindow_defers_outsideWindow_runs() {
        let now = Date()
        let hour: TimeInterval = 3600
        XCTAssertFalse(AppState.shouldRescreenStrangers(last: now.addingTimeInterval(-1 * hour), now: now))
        XCTAssertFalse(AppState.shouldRescreenStrangers(last: now.addingTimeInterval(-5.9 * hour), now: now))
        XCTAssertTrue(AppState.shouldRescreenStrangers(last: now.addingTimeInterval(-6 * hour), now: now))
        XCTAssertTrue(AppState.shouldRescreenStrangers(last: now.addingTimeInterval(-48 * hour), now: now))
    }
}

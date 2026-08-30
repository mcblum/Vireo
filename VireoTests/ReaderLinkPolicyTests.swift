import XCTest
@testable import Vireo

/// The reader web view's click allowlist (2026-07 security review, L2):
/// `pmfocus:` selects a thread message, http(s)/mailto exit to the OS, and
/// EVERY other scheme a message can link to is blocked — the old policy
/// default-allowed unknown schemes, so a `file:` link could navigate the
/// (sender-controlled) mail view to local content.
final class ReaderLinkPolicyTests: XCTestCase {
    private typealias Action = MailWebView.Coordinator.LinkClickAction

    private func action(_ link: String) -> Action? {
        URL(string: link).map(MailWebView.Coordinator.clickAction(for:))
    }

    func testKnownGoodSchemesExitToTheOS() {
        XCTAssertEqual(action("https://example.com/x"), .openExternal)
        XCTAssertEqual(action("http://example.com/x"), .openExternal)
        XCTAssertEqual(action("mailto:a@b.example"), .openExternal)
        XCTAssertEqual(action("HTTPS://example.com/x"), .openExternal,
                       "scheme comparison is case-insensitive")
    }

    func testFocusLinksSelectTheMessage() {
        XCTAssertEqual(action("pmfocus:id%40host"), .focus("id@host"))
        XCTAssertEqual(action("pmfocus:"), .block, "an empty id can't select anything")
    }

    func testEmbeddedLinksOpenTheirPart() {
        XCTAssertEqual(action("pmembed:2"), .openEmbedded(2))
        XCTAssertEqual(action("pmembed:0"), .openEmbedded(0))
        // Strictly an integer part id — anything else is blocked, so a
        // sender-authored pmembed link can't smuggle arbitrary payloads.
        XCTAssertEqual(action("pmembed:"), .block)
        XCTAssertEqual(action("pmembed:-1"), .block)
        XCTAssertEqual(action("pmembed:2x"), .block)
        XCTAssertEqual(action("pmembed:two"), .block)
    }

    func testForwardCardLinksOpenTheirCard() {
        XCTAssertEqual(action("pmfwd:0"), .openForwardCard(0))
        XCTAssertEqual(action("pmfwd:12"), .openForwardCard(12))
        // Strict integer, like pmembed — sender-authored pmfwd links survive
        // the clean allowlist, so the parse is the whole attack surface.
        XCTAssertEqual(action("pmfwd:"), .block)
        XCTAssertEqual(action("pmfwd:-2"), .block)
        XCTAssertEqual(action("pmfwd:0x1"), .block)
    }

    func testEveryOtherSchemeIsBlocked() {
        XCTAssertEqual(action("file:///etc/passwd"), .block)
        XCTAssertEqual(action("javascript:alert(1)"), .block)
        XCTAssertEqual(action("data:text/html,hi"), .block)
        XCTAssertEqual(action("about:blank"), .block)
        XCTAssertEqual(action("ftp://example.com/x"), .block)
        XCTAssertEqual(action("x-apple.systempreferences:com.apple.preference.security"), .block)
        XCTAssertEqual(action("vnc://example.com"), .block)
    }
}

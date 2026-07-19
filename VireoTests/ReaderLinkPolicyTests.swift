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

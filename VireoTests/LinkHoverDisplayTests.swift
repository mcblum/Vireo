import XCTest
@testable import Vireo

/// The link-hover destination capsule's display policy (0.0.64, Matt's ruling
/// 2026-08-09: "exposing the link you're about to click" as phishing defense).
/// Pure, so these pin the mismatch rules — the warning must catch the classic
/// spoofs without crying wolf on subdomains.
final class LinkHoverDisplayTests: XCTestCase {

    private func show(_ href: String, text: String = "") -> LinkHoverDisplay.Display {
        LinkHoverDisplay.display(for: LinkHoverInfo(href: href, text: text))
    }

    func test_httpLink_showsHostEmphasized_noWarningForProseText() {
        let d = show("https://example.com/path?q=1", text: "Click here to view")
        XCTAssertEqual(d.destination, "https://example.com/path?q=1")
        XCTAssertEqual(d.emphasizedHost, "example.com")
        XCTAssertNil(d.warning, "prose text names no domain — nothing to mismatch")
    }

    func test_textDomainMismatch_warns() {
        let d = show("https://evil.example/login", text: "paypal.com")
        XCTAssertEqual(d.warning, "Text shows “paypal.com” — goes to evil.example")
    }

    func test_subdomain_agrees_noWarning() {
        XCTAssertNil(show("https://www.paypal.com/x", text: "paypal.com").warning)
        XCTAssertNil(show("https://paypal.com/x", text: "www.paypal.com").warning)
    }

    func test_suffixSpoofs_stillWarn() {
        // The classic: the trusted name is a PREFIX of the real host, not a
        // dot-boundary suffix.
        XCTAssertNotNil(show("https://paypal.com.evil.example/x", text: "paypal.com").warning)
        // No dot boundary: notpaypal.com must not pass as paypal.com.
        XCTAssertNotNil(show("https://notpaypal.com/x", text: "paypal.com").warning)
    }

    func test_matchingTextURL_noWarning() {
        XCTAssertNil(show("https://evil.example/x", text: "https://evil.example/x").warning,
                     "a link whose text IS its destination is honest, however ugly")
    }

    func test_mailto_showsBareAddress() {
        let d = show("mailto:person@example.com?subject=Hi")
        XCTAssertEqual(d.destination, "person@example.com")
        XCTAssertNil(d.emphasizedHost)
        XCTAssertNil(d.warning)
    }

    func test_unparseable_showsRawHref() {
        let d = show("not a url at all")
        XCTAssertEqual(d.destination, "not a url at all")
        XCTAssertNil(d.warning)
    }

    func test_domainToken_extraction() {
        XCTAssertEqual(LinkHoverDisplay.domainToken(in: "Visit PayPal.com today!"), "paypal.com")
        XCTAssertEqual(LinkHoverDisplay.domainToken(in: "user@corp.example writes"), "corp.example")
        XCTAssertNil(LinkHoverDisplay.domainToken(in: "Click here"))
        XCTAssertNil(LinkHoverDisplay.domainToken(in: "v1.2 release notes"),
                     "version numbers must not read as domains")
    }

    func test_punycodeHost_shownRaw() {
        // xn-- stays visible — the punycode form IS the anti-spoof honesty.
        let d = show("https://xn--pypal-4ve.com/x", text: "paypal.com")
        XCTAssertEqual(d.emphasizedHost, "xn--pypal-4ve.com")
        XCTAssertNotNil(d.warning)
    }
}

import XCTest
@testable import Vireo

/// Bare URLs typed as text must come out of the reader pipeline as clickable
/// anchors — in escaped plaintext bodies and in sanitized-HTML text nodes —
/// without double-linkifying real anchors or breaking HTML escaping.
final class LinkifyTests: XCTestCase {

    // MARK: - Plaintext path (escapedLinkified)

    func testBareHTTPSURLBecomesAnchor() {
        let out = Linkify.escapedLinkified("check https://example.com today")
        XCTAssertEqual(out, "check <a href=\"https://example.com\">https://example.com</a> today")
    }

    func testWWWURLGetsSchemeInHrefButDisplaysAsTyped() {
        let out = Linkify.escapedLinkified("see www.example.com")
        XCTAssertTrue(out.contains(">www.example.com</a>"), out)
        XCTAssertTrue(out.contains("href=\"http://www.example.com"), out)
    }

    func testEmailBecomesMailto() {
        let out = Linkify.escapedLinkified("write to matt@example.com please")
        XCTAssertTrue(out.contains("href=\"mailto:matt@example.com\""), out)
        XCTAssertTrue(out.contains(">matt@example.com</a>"), out)
    }

    func testTrailingPunctuationStaysOutsideAnchor() {
        let out = Linkify.escapedLinkified("go to https://example.com.")
        XCTAssertTrue(out.hasSuffix("</a>."), out)
    }

    func testParenthesizedURL() {
        let out = Linkify.escapedLinkified("(https://example.com/page)")
        XCTAssertTrue(out.hasPrefix("("), out)
        XCTAssertTrue(out.contains("href=\"https://example.com/page\""), out)
        XCTAssertTrue(out.hasSuffix(")"), out)
    }

    func testAmpersandInQueryIsEscapedInHrefAndText() {
        let out = Linkify.escapedLinkified("https://example.com/?a=1&b=2")
        XCTAssertTrue(out.contains("href=\"https://example.com/?a=1&amp;b=2\""), out)
        XCTAssertTrue(out.contains(">https://example.com/?a=1&amp;b=2</a>"), out)
        XCTAssertFalse(out.contains("&b=2"), out)
    }

    func testSurroundingAngleBracketsAreEscaped() {
        let out = Linkify.escapedLinkified("<https://example.com>")
        XCTAssertTrue(out.hasPrefix("&lt;"), out)
        XCTAssertTrue(out.hasSuffix("&gt;"), out)
        XCTAssertTrue(out.contains("<a href=\"https://example.com\">"), out)
    }

    func testMultipleURLsInOneLine() {
        let out = Linkify.escapedLinkified("https://a.com and https://b.com")
        XCTAssertTrue(out.contains("href=\"https://a.com\""), out)
        XCTAssertTrue(out.contains("href=\"https://b.com\""), out)
        XCTAssertTrue(out.contains("</a> and <a"), out)
    }

    func testURLAtStartAndEnd() {
        XCTAssertTrue(Linkify.escapedLinkified("https://a.com wins").hasPrefix("<a "))
        XCTAssertTrue(Linkify.escapedLinkified("winner: https://a.com").hasSuffix("</a>"))
    }

    func testPlainTextWithoutURLsIsJustEscaped() {
        XCTAssertEqual(Linkify.escapedLinkified("a < b & c > d"), "a &lt; b &amp; c &gt; d")
    }

    func testNewlinesSurviveAroundLinks() {
        let out = Linkify.escapedLinkified("line one\nhttps://example.com\nline three")
        XCTAssertTrue(out.contains("line one\n<a "), out)
        XCTAssertTrue(out.contains("</a>\nline three"), out)
    }

    // MARK: - Sanitized-HTML path (linkify(inSanitizedHTML:))

    func testTextNodeURLGetsAnchor() {
        let out = Linkify.linkify(inSanitizedHTML: "<p>visit https://example.com now</p>")
        XCTAssertTrue(out.contains("<a href=\"https://example.com\">https://example.com</a>"), out)
    }

    func testExistingAnchorIsUntouched() {
        let html = "<p><a href=\"https://example.com\">https://example.com</a></p>"
        let out = Linkify.linkify(inSanitizedHTML: html)
        XCTAssertEqual(out.components(separatedBy: "<a ").count - 1, 1, out)
    }

    func testAnchorWithBareURLLabelIsNotDoubleLinkified() {
        let html = "<p>see <a href=\"https://tracker.example\">www.pretty.example</a></p>"
        let out = Linkify.linkify(inSanitizedHTML: html)
        XCTAssertEqual(out.components(separatedBy: "<a ").count - 1, 1, out)
        XCTAssertTrue(out.contains("href=\"https://tracker.example\""), out)
    }

    func testAttributeValuesAreNotLinkified() {
        let html = "<p><img src=\"https://example.com/pic.png\" alt=\"x\"></p>"
        let out = Linkify.linkify(inSanitizedHTML: html)
        XCTAssertFalse(out.contains("<a "), out)
    }

    func testMixedTextAroundURLPreserved() {
        let out = Linkify.linkify(inSanitizedHTML: "<div>before https://example.com after</div>")
        XCTAssertTrue(out.contains("before "), out)
        XCTAssertTrue(out.contains(" after"), out)
    }

    func testHTMLWithoutBareURLsPassesThrough() {
        let out = Linkify.linkify(inSanitizedHTML: "<p>hello <b>world</b></p>")
        XCTAssertTrue(out.contains("<b>world</b>"), out)
        XCTAssertFalse(out.contains("<a "), out)
    }
}

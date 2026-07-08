import XCTest
@testable import Vireo

/// Tests for `MailtoURL` — the RFC 6068 parser behind Vireo-as-default-client.
/// The cases that matter: recipients in the path AND in a `to=` query item,
/// comma lists, percent-decoding (%20 and + are different animals in mailto —
/// `+` is a literal plus, not a space), header-name case, and non-mailto rejects.
final class MailtoURLTests: XCTestCase {

    private func parse(_ s: String) -> MailtoURL? {
        URL(string: s).flatMap(MailtoURL.init)
    }

    func test_simpleRecipient() {
        XCTAssertEqual(parse("mailto:a@b.com")?.to, ["a@b.com"])
    }

    func test_commaSeparatedRecipientsInPath() {
        XCTAssertEqual(parse("mailto:a@b.com,c@d.com")?.to, ["a@b.com", "c@d.com"])
    }

    func test_subjectAndBodyArePercentDecoded() {
        let m = parse("mailto:a@b.com?subject=Hello%20World&body=Line%201%0ALine%202")
        XCTAssertEqual(m?.subject, "Hello World")
        XCTAssertEqual(m?.body, "Line 1\nLine 2")
    }

    func test_plusIsLiteralNotSpace() {
        // RFC 6068 uses percent-encoding only; "+" in a mailto stays a plus
        // (it's a valid email local-part character: user+tag@).
        let m = parse("mailto:user+tag@b.com?subject=a+b")
        XCTAssertEqual(m?.to, ["user+tag@b.com"])
        XCTAssertEqual(m?.subject, "a+b")
    }

    func test_toQueryItemAccumulatesWithPath() {
        XCTAssertEqual(parse("mailto:a@b.com?to=c@d.com")?.to, ["a@b.com", "c@d.com"])
    }

    func test_ccAndBcc() {
        let m = parse("mailto:a@b.com?cc=c@d.com,e@f.com&bcc=g@h.com")
        XCTAssertEqual(m?.cc, ["c@d.com", "e@f.com"])
        XCTAssertEqual(m?.bcc, ["g@h.com"])
    }

    func test_headerNamesAreCaseInsensitive() {
        let m = parse("mailto:a@b.com?Subject=Hi&CC=c@d.com")
        XCTAssertEqual(m?.subject, "Hi")
        XCTAssertEqual(m?.cc, ["c@d.com"])
    }

    func test_emptyMailtoParsesWithNoRecipients() {
        // Some apps use a bare "mailto:" for "open a blank message".
        let m = parse("mailto:")
        XCTAssertNotNil(m)
        XCTAssertEqual(m?.to, [])
    }

    func test_unknownHeadersAreIgnored() {
        let m = parse("mailto:a@b.com?in-reply-to=%3Cid%3E&subject=Hi")
        XCTAssertEqual(m?.subject, "Hi")
    }

    func test_nonMailtoIsRejected() {
        XCTAssertNil(parse("https://example.com"))
        XCTAssertNil(parse("mailt:a@b.com"))
    }

    func test_schemeIsCaseInsensitive() {
        XCTAssertEqual(parse("MAILTO:a@b.com")?.to, ["a@b.com"])
    }

    func test_whitespaceAroundRecipientsIsTrimmed() {
        XCTAssertEqual(parse("mailto:a@b.com,%20c@d.com")?.to, ["a@b.com", "c@d.com"])
    }
}

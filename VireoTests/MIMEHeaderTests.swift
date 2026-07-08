import XCTest
@testable import Vireo

/// Tests for `MIMEHeader.decode` — RFC 2047 encoded-word decoding for raw header
/// values the classifier reads straight off disk. Subtle string logic (charsets,
/// Q vs B, the adjacent-encoded-word whitespace rule) that's easy to break.
final class MIMEHeaderTests: XCTestCase {
    func test_passesPlainTextThrough() {
        XCTAssertEqual(MIMEHeader.decode("Just a normal subject"), "Just a normal subject")
    }

    func test_decodesBase64EncodedWord() {
        XCTAssertEqual(MIMEHeader.decode("=?utf-8?B?Q2Fmw6k=?="), "Café")
    }

    func test_decodesQEncodedWord() {
        XCTAssertEqual(MIMEHeader.decode("=?utf-8?Q?Caf=C3=A9?="), "Café")
    }

    func test_qEncodingTreatsUnderscoreAsSpace() {
        XCTAssertEqual(MIMEHeader.decode("=?utf-8?Q?Hello_World?="), "Hello World")
    }

    func test_decodesISO8859_1() {
        XCTAssertEqual(MIMEHeader.decode("=?iso-8859-1?Q?Caf=E9?="), "Café")
    }

    func test_dropsWhitespaceBetweenAdjacentEncodedWords() {
        // RFC 2047 §6.2: whitespace separating two encoded-words is not displayed.
        XCTAssertEqual(MIMEHeader.decode("=?utf-8?Q?Caf?= =?utf-8?Q?=C3=A9?="), "Café")
    }

    func test_keepsTextSurroundingAnEncodedWord() {
        XCTAssertEqual(MIMEHeader.decode("Re: =?utf-8?Q?Caf=C3=A9?= today"), "Re: Café today")
    }

    func test_leavesUndecodableTokenIntact() {
        // Bad base64 can't decode → the raw token is preserved rather than dropped.
        let raw = "=?utf-8?B?not valid base64!?="
        XCTAssertEqual(MIMEHeader.decode(raw), raw)
    }
}

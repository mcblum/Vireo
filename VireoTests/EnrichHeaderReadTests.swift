import XCTest
@testable import Vireo

/// The enrich path's head-read parsing (perf wave 2026-07-19): Cc backfill and
/// List-Unsubscribe now come from a bounded `MaildirMessage.headData` read of
/// the message's own maildir file instead of one `notmuch show --format=raw`
/// subprocess per message. These tests pin that the file-read pipeline
/// (headData → headerBlock → applying) yields the same values the raw
/// subprocess produced for the same bytes.
final class EnrichHeaderReadTests: XCTestCase {

    private var fixtureURL: URL!

    /// A realistic RFC822 head: folded Cc, both unsubscribe headers, and a body
    /// containing a header-shaped line that must NOT parse. LF line endings —
    /// what mbsync actually writes to the maildir (and therefore the exact bytes
    /// `show --format=raw` returned on the old subprocess path). NOTE: a
    /// pure-CRLF file would NOT parse — Swift treats "\r\n" as one grapheme, so
    /// `headerBlock`'s split on "\n" never fires — but that's a pre-existing
    /// `headerBlock` trait shared by both paths, not a head-read regression.
    private let raw = "Delivered-To: matt+news@mattblum.com\n" +
        "Delivered-To: earlier-hop@relay.example\n" +
        "From: News <news@example.com>\n" +
        "To: matt@mattblum.com\n" +
        "Cc: Jane Doe <jane@example.com>,\n" +
        "  bob@example.org\n" +
        "Subject: July digest\n" +
        "List-Unsubscribe: <https://example.com/unsub?u=1>, <mailto:unsub@example.com?subject=stop>\n" +
        "List-Unsubscribe-Post: List-Unsubscribe=One-Click\n" +
        "\n" +
        "Body text.\n" +
        "Not-A-Header: this line is body, not a header\n"

    override func setUpWithError() throws {
        fixtureURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("enrich-head-read-\(UUID().uuidString).eml")
        try raw.data(using: .utf8)!.write(to: fixtureURL)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: fixtureURL)
    }

    /// The message shape `show`'s JSON hands enrich: no Cc (notmuch omits it),
    /// filenames pointing at the on-disk fixture.
    private func parsedMessage(cc: [EmailAddress] = []) -> ParsedMessage {
        ParsedMessage(id: "m1", from: EmailAddress(name: "News", address: "news@example.com"),
                      to: [EmailAddress(name: nil, address: "matt@mattblum.com")],
                      cc: cc, subject: "July digest", date: Date(), tags: [],
                      body: "Body text.", isHTML: false,
                      filenames: [fixtureURL.path])
    }

    private func headersFromFixture() throws -> [String: String] {
        let head = try XCTUnwrap(MaildirMessage.headData(atPath: fixtureURL.path, limit: 64 * 1024))
        return NotmuchClient.headerBlock(head)
    }

    func test_headRead_parsesFoldedCcAndUnsubscribeHeaders() throws {
        let headers = try headersFromFixture()
        // Continuation line unfolds into one Cc value; body lines never parse.
        XCTAssertEqual(headers["cc"], "Jane Doe <jane@example.com>, bob@example.org")
        XCTAssertEqual(headers["list-unsubscribe"],
                       "<https://example.com/unsub?u=1>, <mailto:unsub@example.com?subject=stop>")
        XCTAssertEqual(headers["list-unsubscribe-post"], "List-Unsubscribe=One-Click")
        XCTAssertNil(headers["not-a-header"])
    }

    func test_applying_backfillsCcAndUnsubscribe() throws {
        let out = NotmuchClient.applying(headers: try headersFromFixture(), to: parsedMessage())
        XCTAssertEqual(out.cc.map(\.address), ["jane@example.com", "bob@example.org"])
        XCTAssertEqual(out.cc.first?.name, "Jane Doe")
        let unsub = try XCTUnwrap(out.unsubscribe)
        XCTAssertEqual(unsub.httpURL, "https://example.com/unsub?u=1")
        XCTAssertEqual(unsub.mailto, "unsub@example.com")
        XCTAssertEqual(unsub.mailtoSubject, "stop")
        XCTAssertTrue(unsub.oneClick)
    }

    func test_applying_neverOverwritesAnExistingCc() throws {
        // `show` sometimes DOES carry Cc — the backfill only fills a blank.
        let existing = [EmailAddress(name: nil, address: "kept@example.net")]
        let out = NotmuchClient.applying(headers: try headersFromFixture(),
                                         to: parsedMessage(cc: existing))
        XCTAssertEqual(out.cc, existing)
    }

    func test_applying_noUnsubscribeHeaders_yieldsNilInfo() {
        let out = NotmuchClient.applying(headers: ["cc": "x@y.example"], to: parsedMessage())
        XCTAssertNil(out.unsubscribe)
    }

    func test_applying_backfillsDeliveredTo_topmostHeaderWins() throws {
        // Delivered-To is prepended per hop; headerBlock keeps the FIRST
        // occurrence — the final delivery, i.e. the alias/plus-address the
        // reply-from-identity matching needs. Absent header → empty.
        let out = NotmuchClient.applying(headers: try headersFromFixture(), to: parsedMessage())
        XCTAssertEqual(out.deliveredTo.map(\.address), ["matt+news@mattblum.com"])
        let none = NotmuchClient.applying(headers: [:], to: parsedMessage())
        XCTAssertEqual(none.deliveredTo, [])
    }

    func test_headData_missingFile_isNil() {
        // The nil that routes enrich to its subprocess fallback (stale index).
        XCTAssertNil(MaildirMessage.headData(atPath: fixtureURL.path + ".gone", limit: 64 * 1024))
    }
}

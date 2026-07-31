import XCTest
@testable import Vireo

/// The HTML→editor deserializer (0.0.39 draft polish). The strongest property
/// is the ROUND TRIP: for HTML the serializer itself produced, deserializing
/// and re-serializing must yield the identical string — that's "a synced-down
/// draft resumes at full fidelity" stated as an invariant.
final class RichTextDeserializerTests: XCTestCase {

    /// serialize(deserialize(html)) == html for the serializer's own output.
    private func assertRoundTrips(_ html: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let attr = RichTextDeserializer.attributedString(fromHTML: html) else {
            XCTFail("deserializer returned nil for \(html)", file: file, line: line)
            return
        }
        XCTAssertEqual(RichTextSerializer.html(from: attr), html, file: file, line: line)
    }

    func test_roundTrip_bodyParagraphs_andEmptyLine() {
        assertRoundTrips("<div>Hello there.</div><div><br></div><div>Second paragraph.</div>")
    }

    func test_roundTrip_smallFinePrint() {
        // The 0.0.55 fine-print block: <small> is the semantic element, and a
        // synced-down draft must resume it at full fidelity.
        assertRoundTrips("<div>Body text.</div><div><small>CONFIDENTIALITY NOTICE: fine print.</small></div>")
    }

    func test_smallBlock_serializesAndCarriesTheAttribute() {
        let s = NSMutableAttributedString(string: "legal line", attributes: [
            .pmBlock: BlockStyle.small.rawValue,
            .font: EditorFont.small,
            .paragraphStyle: BlockStyle.small.paragraphStyle(),
        ])
        XCTAssertEqual(RichTextSerializer.html(from: s),
                       "<div><small>legal line</small></div>")
        let back = RichTextDeserializer.attributedString(
            fromHTML: "<div><small>legal line</small></div>")
        XCTAssertEqual(back?.attribute(.pmBlock, at: 0, effectiveRange: nil) as? String,
                       BlockStyle.small.rawValue)
    }

    func test_roundTrip_inlineStyles() {
        assertRoundTrips("<div>a <strong>bold</strong> and <em>italic</em> and <u>under</u> and <s>gone</s> word</div>")
    }

    func test_roundTrip_inlineCode() {
        assertRoundTrips("<div>run <code>notmuch new</code> now</div>")
    }

    func test_roundTrip_link() {
        assertRoundTrips("<div>see <a href=\"https://vireo.example/x?a=1\" style=\"color:#7c4585\">the docs</a></div>")
    }

    func test_roundTrip_headings() {
        // The serializer's real heading form: h1/h2 base fonts are bold/semibold
        // weights, which the inline trait pass wraps in <strong> — so that IS
        // the round-trip target. (Plain <h1>x</h1> from a foreign client still
        // deserializes; it just re-serializes into this canonical form.)
        assertRoundTrips("<h1><strong>Big</strong></h1><h2><strong>Smaller</strong></h2><div>body</div>")
    }

    func test_foreignHeadings_normalizeToCanonicalForm() throws {
        let attr = try XCTUnwrap(RichTextDeserializer.attributedString(fromHTML: "<h1>Big</h1>"))
        XCTAssertEqual(RichTextSerializer.html(from: attr), "<h1><strong>Big</strong></h1>")
    }

    func test_roundTrip_quoteBlock_multiLine() {
        assertRoundTrips("<blockquote><div>first quoted line</div><div>second quoted line</div></blockquote><div>reply</div>")
    }

    func test_roundTrip_codeBlock_multiLine() {
        assertRoundTrips("<pre><code>let a = 1\nlet b = 2</code></pre>")
    }

    func test_roundTrip_bulletList() {
        assertRoundTrips("<ul><li>one</li><li>two</li></ul>")
    }

    func test_roundTrip_numberedList() {
        assertRoundTrips("<ol><li>first</li><li>second</li></ol>")
    }

    func test_roundTrip_nestedList() {
        assertRoundTrips("<ul><li>outer<ul><li>inner</li></ul></li><li>outer two</li></ul>")
    }

    func test_roundTrip_softLineBreak() {
        assertRoundTrips("<div>line one<br>line two</div>")
    }

    // MARK: - Foreign HTML maps into the allowed set

    func test_foreignHTML_paragraphsAndBold_survive() throws {
        let attr = try XCTUnwrap(RichTextDeserializer.attributedString(
            fromHTML: "<p style=\"margin:1em\">Hi <b>Matt</b>,</p><p><span>let's talk.</span></p>"))
        let plain = RichTextSerializer.plain(from: attr)
        XCTAssertTrue(plain.contains("Hi Matt,"))
        XCTAssertTrue(plain.contains("let's talk."))
        XCTAssertTrue(RichTextSerializer.html(from: attr).contains("<strong>Matt</strong>"))
    }

    func test_foreignHTML_unknownTagsContributeText() throws {
        let attr = try XCTUnwrap(RichTextDeserializer.attributedString(
            fromHTML: "<table><tr><td>cell text</td></tr></table>"))
        XCTAssertTrue(attr.string.contains("cell text"))
    }

    // MARK: - Inline images

    func test_cidImage_resolvesThroughCallback_missingPartDropsImageOnly() throws {
        let bytes = Data([0x89, 0x50])
        let attr = try XCTUnwrap(RichTextDeserializer.attributedString(
            fromHTML: "<div>before <img src=\"cid:abc\" width=\"120\"> after</div><div><img src=\"cid:gone\"></div>",
            inlineImage: { cid in
                cid == "abc" ? PMInlineImage(cid: "abc", mimeType: "image/png", data: bytes, displayWidth: 120) : nil
            }))
        var found: PMInlineImage?
        attr.enumerateAttribute(.pmInlineImage, in: NSRange(location: 0, length: attr.length)) { v, _, _ in
            if let img = v as? PMInlineImage { found = img }
        }
        XCTAssertEqual(found?.cid, "abc")
        XCTAssertEqual(found?.data, bytes)
        XCTAssertTrue(attr.string.contains("before"))
        XCTAssertTrue(attr.string.contains("after"))
    }

    // MARK: - DraftOpener integration

    func test_draftOpener_usesDeserializerForHTMLBodies() {
        let m = ParsedMessage(id: "d@x", from: EmailAddress(name: nil, address: "me@x.example"),
                              to: [], cc: [], subject: "draft", date: Date(), tags: ["draft"],
                              body: "<div>styled <strong>draft</strong></div>", isHTML: true)
        let body = DraftOpener.body(from: m)
        XCTAssertEqual(RichTextSerializer.html(from: body), "<div>styled <strong>draft</strong></div>")
    }
}

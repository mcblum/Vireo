import XCTest
@testable import Vireo

/// Forwarding must deliver the ORIGINAL message, not Vireo's rendering of it.
/// An HTML original rides the draft as ForwardedOriginal and OutgoingContent
/// appends it verbatim below the user's text at send; its cid: inline images
/// are carried under their original Content-IDs (AppState.forwardedInlineImages).
final class ForwardOriginalTests: XCTestCase {

    private struct PartUnavailable: Error {}

    private func fixtureMessage(inlineParts: [ParsedMessage.InlinePart] = []) -> ParsedMessage {
        var m = ParsedMessage(
            id: "msg-1@example",
            from: EmailAddress(name: "Ada", address: "ada@example.com"),
            to: [EmailAddress(name: "Matt", address: "matt@example.com")],
            cc: [], subject: "Q3 <Report> & Co", date: Date(timeIntervalSince1970: 86_400),
            tags: [], body: "<p>original <b>rich</b> content</p>", isHTML: true)
        m.inlineParts = inlineParts
        return m
    }

    private func forwardDraft(userText: String, original m: ParsedMessage) -> ComposeDraft {
        let draft = ComposeDraft(subject: "Fwd: \(m.subject)",
                                 body: NSAttributedString(string: userText))
        draft.forwardedOriginal = ForwardedOriginal(of: m, html: m.body,
                                                    plain: HTMLSanitizer.plainText(from: m.body))
        return draft
    }

    // MARK: - OutgoingContent.assemble

    func testPlainDraftPassesThroughUnchanged() {
        let draft = ComposeDraft(subject: "Hello", body: NSAttributedString(string: "Just text"))
        let (html, plain, inline) = OutgoingContent.assemble(from: draft)
        XCTAssertEqual(html, RichTextSerializer.html(from: draft.body))
        XCTAssertEqual(plain, RichTextSerializer.plain(from: draft.body))
        XCTAssertTrue(inline.isEmpty)
        XCTAssertFalse(html.contains("Forwarded message"))
    }

    func testForwardCarriesOriginalHTMLBelowUserText() {
        let draft = forwardDraft(userText: "FYI, see below.", original: fixtureMessage())
        let (html, plain, _) = OutgoingContent.assemble(from: draft)

        // The original goes out VERBATIM — markup intact, not flattened.
        XCTAssertTrue(html.contains("<p>original <b>rich</b> content</p>"))
        // Ordered: user's words, then the forwarded-message header, then the original.
        let user = html.range(of: "FYI, see below.")
        let header = html.range(of: "---------- Forwarded message ----------")
        let original = html.range(of: "original <b>rich</b>")
        XCTAssertNotNil(user); XCTAssertNotNil(header); XCTAssertNotNil(original)
        XCTAssertTrue(user!.lowerBound < header!.lowerBound)
        XCTAssertTrue(header!.upperBound <= original!.lowerBound)
        // The text/plain alternative mirrors the same structure, flattened.
        XCTAssertTrue(plain.contains("FYI, see below."))
        XCTAssertTrue(plain.contains("---------- Forwarded message ----------"))
        XCTAssertTrue(plain.contains("From: Ada"))
    }

    func testForwardHeaderEscapesHTMLInHeaders() {
        let draft = forwardDraft(userText: "", original: fixtureMessage())
        let (html, _, _) = OutgoingContent.assemble(from: draft)
        XCTAssertTrue(html.contains("Subject: Q3 &lt;Report&gt; &amp; Co"))
        XCTAssertFalse(OutgoingContent.headerHTML(draft.forwardedOriginal!).contains("<Report>"))
    }

    func testForwardedInlineImagesRideTheOutgoingMessage() {
        let draft = forwardDraft(userText: "", original: fixtureMessage())
        var fwd = draft.forwardedOriginal!
        fwd.inlineImages = [.init(cid: "logo@x", mimeType: "image/png", data: Data([1, 2]))]
        draft.forwardedOriginal = fwd
        let (_, _, inline) = OutgoingContent.assemble(from: draft)
        XCTAssertEqual(inline.map(\.cid), ["logo@x"])
        XCTAssertEqual(inline.first?.data, Data([1, 2]))
    }

    // MARK: - AppState.forwardedInlineImages

    func testOnlyReferencedInlinePartsAreCarried() async {
        let m = fixtureMessage(inlineParts: [
            .init(partID: 2, contentID: "logo@x", mimeType: "image/png"),
            .init(partID: 3, contentID: "unreferenced@x", mimeType: "image/png"),
        ])
        let images = await AppState.forwardedInlineImages(
            of: m, referencedIn: "<img src=\"cid:logo@x\">") { id, part in
                XCTAssertEqual(id, "msg-1@example")
                XCTAssertEqual(part, 2)   // the unreferenced part is never fetched
                return Data([7])
            }
        XCTAssertEqual(images.map(\.cid), ["logo@x"])
    }

    func testUnloadableInlinePartIsSkippedNotSentEmpty() async {
        let m = fixtureMessage(inlineParts: [
            .init(partID: 2, contentID: "a@x", mimeType: "image/png"),
            .init(partID: 3, contentID: "b@x", mimeType: "image/jpeg"),
        ])
        let images = await AppState.forwardedInlineImages(
            of: m, referencedIn: "cid:a@x cid:b@x") { _, part in
                guard part == 3 else { throw PartUnavailable() }
                return Data([9])
            }
        XCTAssertEqual(images.map(\.cid), ["b@x"])
    }

    func testDuplicateContentIDsCollapseToOne() async {
        let m = fixtureMessage(inlineParts: [
            .init(partID: 2, contentID: "a@x", mimeType: "image/png"),
            .init(partID: 4, contentID: "a@x", mimeType: "image/png"),
        ])
        let images = await AppState.forwardedInlineImages(
            of: m, referencedIn: "cid:a@x") { _, _ in Data([1]) }
        XCTAssertEqual(images.count, 1)
    }

    // MARK: - HTMLSanitizer.forwardableHTML

    func testForwardableHTMLKeepsMarkupDropsScriptsHoistsHeadStyles() throws {
        #if canImport(SwiftSoup)
        let raw = """
        <html><head><style>.hero { color: red; }</style></head>
        <body><table><tr><td style="padding:8px">cell</td></tr></table>
        <script>alert(1)</script><p class="hero">styled</p></body></html>
        """
        let out = HTMLSanitizer.forwardableHTML(raw)
        XCTAssertTrue(out.contains(".hero { color: red; }"))          // head style survives
        XCTAssertTrue(out.contains("padding:8px"))                    // layout markup intact
        XCTAssertFalse(out.contains("alert(1)"))                      // scripts dropped
        XCTAssertFalse(out.lowercased().contains("<script"))
        #else
        throw XCTSkip("SwiftSoup unavailable in this harness")
        #endif
    }

    // MARK: - DraftStore round-trip

    func testForwardedOriginalSurvivesTheDraftRecordCodec() throws {
        var fwd = ForwardedOriginal(of: fixtureMessage(), html: "<p>x</p>", plain: "x")
        fwd.inlineImages = [.init(cid: "a@x", mimeType: "image/png", data: Data([3, 4]))]
        let data = try JSONEncoder().encode(fwd)
        let back = try JSONDecoder().decode(ForwardedOriginal.self, from: data)
        XCTAssertEqual(back, fwd)
    }
}

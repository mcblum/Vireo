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

    // MARK: - Reply quote (0.0.55)

    private func replyDraft(userText: String, original m: ParsedMessage) -> ComposeDraft {
        let draft = ComposeDraft(subject: "Re: \(m.subject)",
                                 body: NSAttributedString(string: userText))
        draft.forwardedOriginal = ForwardedOriginal(of: m, html: m.body,
                                                    plain: HTMLSanitizer.plainText(from: m.body),
                                                    kind: .replyQuote)
        return draft
    }

    func testReplyQuoteCarriesOriginalInBlockquoteBelowUserText() {
        let draft = replyDraft(userText: "Thanks — agreed.", original: fixtureMessage())
        let (html, _, _) = OutgoingContent.assemble(from: draft)

        // The original goes out VERBATIM inside a blockquote, under an
        // attribution line — never the forwarded-message header.
        XCTAssertTrue(html.contains("<p>original <b>rich</b> content</p>"))
        XCTAssertTrue(html.contains("<blockquote"))
        XCTAssertTrue(html.contains("</blockquote>"))
        XCTAssertFalse(html.contains("Forwarded message"))
        let user = html.range(of: "Thanks — agreed.")
        let attribution = html.range(of: "wrote:")
        let original = html.range(of: "original <b>rich</b>")
        XCTAssertNotNil(user); XCTAssertNotNil(attribution); XCTAssertNotNil(original)
        XCTAssertTrue(user!.lowerBound < attribution!.lowerBound)
        XCTAssertTrue(attribution!.upperBound <= original!.lowerBound)
        // The blockquote opens after the attribution and closes after the original.
        let openQuote = html.range(of: "<blockquote")
        XCTAssertTrue(attribution!.upperBound <= openQuote!.lowerBound)
    }

    func testReplyQuotePlainPartPrefixesEveryLine() {
        let draft = ComposeDraft(subject: "Re: x",
                                 body: NSAttributedString(string: "Inline answer."))
        draft.forwardedOriginal = ForwardedOriginal(of: fixtureMessage(), html: "<p>x</p>",
                                                    plain: "line one\nline two",
                                                    kind: .replyQuote)
        let (_, plain, _) = OutgoingContent.assemble(from: draft)

        XCTAssertTrue(plain.contains("Inline answer."))
        XCTAssertTrue(plain.contains("wrote:"))
        // Every quoted line carries the universal "> " marker.
        let quotedLines = plain.components(separatedBy: "\n").filter { $0.hasPrefix("> ") }
        XCTAssertTrue(quotedLines.contains(where: { $0.contains("line one") }))
        XCTAssertTrue(quotedLines.contains(where: { $0.contains("line two") }))
        XCTAssertFalse(plain.contains("Forwarded message"))
    }

    func testReplyAttributionIsRecognizedByOurOwnQuoteDetection() {
        // The attribution line must keep matching HTMLSanitizer's
        // attributionPatterns (^on\s.+\swrote:$) — the reader's quote collapse
        // and every other client's detection key on this exact shape.
        let fwd = ForwardedOriginal(of: fixtureMessage(), html: "<p>x</p>", plain: "x",
                                    kind: .replyQuote)
        let attribution = OutgoingContent.attributionLine(fwd)
        let stripped = HTMLSanitizer.stripQuotesPlaintext("my new words\n\(attribution)\nquoted text")
        XCTAssertEqual(stripped, "my new words")
    }

    func testReplyQuoteInlineImagesRideTheOutgoingMessage() {
        let draft = replyDraft(userText: "", original: fixtureMessage())
        var fwd = draft.forwardedOriginal!
        fwd.inlineImages = [.init(cid: "chart@x", mimeType: "image/png", data: Data([5, 6]))]
        draft.forwardedOriginal = fwd
        let (_, _, inline) = OutgoingContent.assemble(from: draft)
        XCTAssertEqual(inline.map(\.cid), ["chart@x"])
    }

    func testLegacyRecordWithoutKindDecodesAsForward() throws {
        // Draft records written before 0.0.55 carry no `kind` — they must keep
        // decoding, and they mean a forward (the only carried kind then).
        var fwd = ForwardedOriginal(of: fixtureMessage(), html: "<p>x</p>", plain: "x")
        fwd.inlineImages = []
        var json = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(fwd)) as! [String: Any]
        json.removeValue(forKey: "kind")
        json.removeValue(forKey: "inlineImages")
        let legacy = try JSONSerialization.data(withJSONObject: json)
        let back = try JSONDecoder().decode(ForwardedOriginal.self, from: legacy)
        XCTAssertEqual(back.kind, .forward)
        XCTAssertTrue(back.inlineImages.isEmpty)
    }

    func testReplyQuoteKindSurvivesTheDraftRecordCodec() throws {
        let fwd = ForwardedOriginal(of: fixtureMessage(), html: "<p>x</p>", plain: "x",
                                    kind: .replyQuote)
        let back = try JSONDecoder().decode(ForwardedOriginal.self,
                                            from: JSONEncoder().encode(fwd))
        XCTAssertEqual(back.kind, .replyQuote)
        XCTAssertEqual(back, fwd)
    }

    // MARK: - DraftBody.meltedQuote (the one-way "Edit as text")

    func testMeltedQuoteBuildsAttributionPlusEditableQuoteBlock() {
        let fwd = ForwardedOriginal(of: fixtureMessage(), html: "<p>x</p>",
                                    plain: "  first line\nsecond line  ",
                                    kind: .replyQuote)
        let melted = DraftBody.meltedQuote(from: fwd)
        let text = melted.string
        XCTAssertTrue(text.hasPrefix("On "))
        XCTAssertTrue(text.contains("wrote:\n"))
        XCTAssertTrue(text.contains("first line\nsecond line"))
        // The quoted text carries the editable quote block attribute; the
        // attribution line does not (it's a plain body line).
        let quoteStart = (text as NSString).range(of: "first line").location
        let block = melted.attribute(.pmBlock, at: quoteStart, effectiveRange: nil) as? String
        XCTAssertEqual(block, BlockStyle.quote.rawValue)
        let attributionBlock = melted.attribute(.pmBlock, at: 0, effectiveRange: nil) as? String
        XCTAssertNil(attributionBlock)
    }

    func testMeltedQuoteWithEmptyPlainIsJustTheAttribution() {
        let fwd = ForwardedOriginal(of: fixtureMessage(), html: "<p>x</p>", plain: "  \n ",
                                    kind: .replyQuote)
        let melted = DraftBody.meltedQuote(from: fwd)
        XCTAssertTrue(melted.string.hasSuffix("wrote:\n"))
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

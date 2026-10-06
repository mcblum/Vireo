import XCTest
@testable import Vireo

/// HTML MODE (0.0.81): a draft whose body is raw HTML — the escape hatch for a
/// designed email the compose editor's closed vocabulary can't express. The
/// wire shape is the part that matters: the markup must go out exactly as
/// authored, keep its own <head>/<style> if it brought one, still carry a
/// text/plain alternative, and survive a save.
@MainActor
final class HTMLBodyDraftTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("html-body-draft-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        BundledTools.supportDirectoryOverride = tempRoot
    }

    override func tearDownWithError() throws {
        BundledTools.supportDirectoryOverride = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private let designed = """
    <!DOCTYPE html><html><head><style>.btn{background:#7C4585;color:#fff}</style></head>\
    <body><table><tr><td><a class="btn" href="https://example.com">Read more</a></td></tr></table>\
    <p>Thanks for reading.</p></body></html>
    """

    // MARK: - Which bodies get a wrapper

    func testFragmentsKeepTheWrapperTheyAlwaysHad() {
        let fragment = "<div>Hello</div>"
        XCTAssertFalse(OutgoingHTMLDocument.isCompleteDocument(fragment))
        XCTAssertEqual(OutgoingHTMLDocument.document(for: fragment),
                       "<!DOCTYPE html><html><body><div>Hello</div></body></html>")
    }

    func testACompleteDocumentIsPassedThroughUntouched() {
        XCTAssertTrue(OutgoingHTMLDocument.isCompleteDocument(designed))
        XCTAssertEqual(OutgoingHTMLDocument.document(for: designed), designed,
                       "nesting it in a second <html><body> buries the <style>")
    }

    func testDocumentDetectionMatchesTheTagNotTheWord() {
        // Prose about HTML is a fragment; an <html> with attributes is not.
        XCTAssertFalse(OutgoingHTMLDocument.isCompleteDocument("<div>I love &lt;htmlish&gt; things</div>"))
        XCTAssertFalse(OutgoingHTMLDocument.isCompleteDocument("<div>see <htmlfoo></div>"))
        XCTAssertTrue(OutgoingHTMLDocument.isCompleteDocument("<html lang=\"en\"><body>x</body></html>"))
        XCTAssertTrue(OutgoingHTMLDocument.isCompleteDocument("<HTML><BODY>x</BODY></HTML>"))
        // A doctype with no html element still needs wrapping.
        XCTAssertFalse(OutgoingHTMLDocument.isCompleteDocument("<!DOCTYPE html><div>x</div>"))
    }

    // MARK: - Assembly

    func testHTMLModeSendsTheMarkupVerbatim() {
        let draft = ComposeDraft(subject: "Designed")
        draft.htmlBody = designed
        let out = OutgoingContent.assemble(from: draft)
        XCTAssertEqual(out.html, designed, "the authored markup must not be re-serialized")
        XCTAssertTrue(out.inline.isEmpty, "no editor inline images in HTML mode")
    }

    func testHTMLModeStillCarriesAPlainTextAlternative() {
        let draft = ComposeDraft(subject: "Designed")
        draft.htmlBody = designed
        let plain = OutgoingContent.assemble(from: draft).plain
        XCTAssertTrue(plain.contains("Thanks for reading."), "plain alternative lost the prose: \(plain)")
        XCTAssertFalse(plain.contains("<td>"), "plain alternative still has markup: \(plain)")
        XCTAssertFalse(plain.contains("background:#7C4585"), "CSS leaked into the plain part: \(plain)")
    }

    func testHTMLModeIgnoresTheRichBodyRatherThanConcatenating() {
        let draft = ComposeDraft(subject: "Designed",
                                 body: NSAttributedString(string: "leftover rich text"))
        draft.htmlBody = designed
        XCTAssertFalse(OutgoingContent.assemble(from: draft).html.contains("leftover rich text"))
    }

    func testHTMLModeDoesNotAppendQuoteFurniture() {
        // A designed email is a complete document; splicing an attribution block
        // after </html> renders unpredictably. HTML mode is for composing.
        let draft = ComposeDraft(subject: "Designed")
        draft.htmlBody = designed
        let original = ParsedMessage(
            id: "msg-1@example",
            from: EmailAddress(name: "Ada", address: "ada@example.com"),
            to: [EmailAddress(name: "Matt", address: "matt@example.com")],
            cc: [], subject: "Re: x", date: Date(timeIntervalSince1970: 86_400),
            tags: [], body: "<p>original message</p>", isHTML: true)
        draft.forwardedOriginal = ForwardedOriginal(of: original, html: original.body,
                                                    plain: "original message", kind: .replyQuote)
        XCTAssertEqual(OutgoingContent.assemble(from: draft).html, designed)
    }

    // MARK: - The draft itself

    func testAnHTMLOnlyDraftIsNotEmpty() {
        let draft = ComposeDraft()
        XCTAssertTrue(draft.isEmpty, "precondition")
        draft.htmlBody = designed
        XCTAssertFalse(draft.isEmpty, "an HTML body is content — closing must keep it")
        XCTAssertTrue(draft.isHTMLMode)
    }

    func testWhitespaceOnlyHTMLIsStillEmpty() {
        let draft = ComposeDraft()
        draft.htmlBody = "   \n  "
        XCTAssertTrue(draft.isEmpty, "a blank HTML body must not resurrect a blank draft as a pill")
    }

    func testHTMLBodySurvivesASaveAndRestore() throws {
        let store = DraftStore()
        let draft = ComposeDraft(subject: "Designed")
        draft.htmlBody = designed
        store.save(draft)   // asynchronous since #21; loadAll waits for it

        let restored = try XCTUnwrap(store.loadAll().first { $0.id == draft.id })
        XCTAssertEqual(restored.htmlBody, designed)
        XCTAssertTrue(restored.isHTMLMode, "a designed draft must reopen in the source editor")
    }

    func testClearingHTMLModeReturnsTheRichBodyItHad() throws {
        let store = DraftStore()
        let draft = ComposeDraft(subject: "Both",
                                 body: NSAttributedString(string: "the rich body"))
        draft.htmlBody = designed
        store.save(draft)   // asynchronous since #21; loadAll waits for it

        let restored = try XCTUnwrap(store.loadAll().first { $0.id == draft.id })
        restored.htmlBody = nil
        XCTAssertFalse(restored.isHTMLMode)
        XCTAssertEqual(restored.body.string, "the rich body",
                       "HTML mode must not destroy the rich body it was layered over")
    }
}

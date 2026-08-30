import XCTest
@testable import Vireo

/// Quote handling in the reader. Two eras of field finds pin this file:
///
/// 2026-07-16 ("teen band" thread): iPhone Mail pasted the quoted message as
/// bare `<div>`s after the "On … wrote:" attribution — NO `<blockquote
/// type=cite>`, no container any selector could catch — so Matt's own reply
/// rendered fully inside the newest message's block. When an attribution line
/// is NOT followed by a marked quote container, everything after it is the
/// quote.
///
/// 2026-08-28 (0.0.70): quote content is COLLAPSED behind a
/// `<details class="vireo-quote">` chip, never deleted — a stripped forward
/// body read as "there is nothing there". These tests pin the wrap semantics:
/// the reply stays visible OUTSIDE the wrapper, the quote survives INSIDE it.
final class QuoteStripTests: XCTestCase {

    /// Position of `needle` relative to the first collapse wrapper: content
    /// inside the wrapper appears after `<details`.
    private func assertCollapsed(_ needle: String, in html: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        guard let wrapper = html.range(of: "<details class=\"vireo-quote\"") else {
            XCTFail("no collapse wrapper in: \(html)", file: file, line: line)
            return
        }
        guard let found = html.range(of: needle) else {
            XCTFail("'\(needle)' missing entirely — content was DELETED, not collapsed", file: file, line: line)
            return
        }
        XCTAssertTrue(found.lowerBound > wrapper.lowerBound,
                      "'\(needle)' rendered OUTSIDE the collapse wrapper", file: file, line: line)
    }

    /// `needle` renders before the first wrapper (i.e. plainly visible).
    private func assertVisible(_ needle: String, in html: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard let found = html.range(of: needle) else {
            XCTFail("'\(needle)' missing from: \(html)", file: file, line: line)
            return
        }
        if let wrapper = html.range(of: "<details class=\"vireo-quote\"") {
            XCTAssertTrue(found.lowerBound < wrapper.lowerBound,
                          "'\(needle)' landed inside the collapse wrapper", file: file, line: line)
        }
    }

    // Trimmed shape of the real offender (iPhone Mail 23F77): reply text,
    // signature div, attribution div, then the whole quoted message in a bare
    // <div dir="ltr"> — inner blockquotes are deeper quote layers.
    private let unmarkedIPhoneReply = """
    <html><body dir="auto">Thank you for the effort here, Matt. Louis is at a camp this week.<br id="lineBreakAtBeginningOfSignature"><div dir="ltr">Chrisanne DuPuis</div><div dir="ltr"><br>On Jul 14, 2026, at 9:26 AM, Matt Blum &lt;matt@mattblum.com&gt; wrote:<br><br></div><div dir="ltr">\u{FEFF}<div>Hello!</div><div><br></div><div>Here is the scheduling poll: <a href="https://example.com/poll">link</a></div><div>Matt</div><div>On Jul 5, 2026 at 8:06 AM, Kirk wrote:</div><blockquote><div>612-555-5854 Kirk</div></blockquote></div></body></html>
    """

    func test_unmarkedIPhoneQuoteCollapses() {
        let html = HTMLSanitizer.sanitize(unmarkedIPhoneReply, stripQuotes: true).html
        assertVisible("Thank you for the effort here", in: html)
        assertVisible("Chrisanne DuPuis", in: html)
        // 0.0.70: the quote is collapsed, NOT deleted — everything from the
        // attribution on lives inside the disclosure chip.
        assertCollapsed("Hello!", in: html)
        assertCollapsed("scheduling poll", in: html)
        assertCollapsed("Kirk", in: html)
        // Both state labels ride in the summary (as class-tagged divs that
        // survive the clean allowlist); reader.css shows one per state.
        XCTAssertTrue(html.contains("vireo-quote-show"))
        XCTAssertTrue(html.contains("Show quoted message"))
        XCTAssertTrue(html.contains("vireo-quote-hide"))
        XCTAssertTrue(html.contains("Hide quoted message"))
    }

    func test_unmarkedQuote_originalModeCollapsesToo() {
        let html = HTMLSanitizer.stripQuotesHTML(unmarkedIPhoneReply)
        assertVisible("Thank you for the effort here", in: html)
        assertCollapsed("Hello!", in: html)
    }

    // A marked (well-formed) Apple Mail reply: the sibling attribution line is
    // still removed in place (the chip stands in for it), the blockquote
    // collapses behind the chip.
    func test_markedAppleMailQuoteCollapses() {
        let html = HTMLSanitizer.sanitize("""
        <html><body dir="auto"><div>Sounds good, see you there.</div><div><br>On Jul 14, 2026, at 9:26 AM, Matt Blum wrote:<br><br></div><blockquote type="cite"><div>Original message text.</div></blockquote></body></html>
        """, stripQuotes: true).html
        assertVisible("Sounds good", in: html)
        XCTAssertFalse(html.contains("wrote:"), "the freestanding attribution line still strips in place")
        assertCollapsed("Original message text", in: html)
        XCTAssertFalse(html.contains("vireo-forward-card"), "a reply-quote must never classify as a forward")
    }

    // Bottom-posted reply: the author's real content FOLLOWS the marked quote.
    // Truncation-wrapping must not fire (the container pass owns marked
    // quotes), so the answer below the blockquote stays plainly visible.
    func test_bottomPostedReplySurvives() {
        let html = HTMLSanitizer.sanitize("""
        <html><body><div>On Jul 14, 2026, at 9:26 AM, Matt Blum wrote:</div><blockquote type="cite"><div>Can you make Thursday?</div></blockquote><div>Yes — Thursday works great for us.</div></body></html>
        """, stripQuotes: true).html
        XCTAssertTrue(html.contains("Thursday works great"))
        XCTAssertFalse(html.contains("wrote:"))
        assertCollapsed("Can you make Thursday", in: html)
        // The reply text comes AFTER the wrapper here (bottom-posted) — assert
        // it is outside by structure: it must not be inside <details>…</details>.
        if let close = html.range(of: "</details>"), let reply = html.range(of: "Thursday works great") {
            XCTAssertTrue(reply.lowerBound > close.lowerBound,
                          "bottom-posted reply must render after (outside) the collapsed quote")
        }
    }

    // A mobile signature is a line to remove in place, never a truncation
    // point — content after it stays.
    func test_signatureLineDoesNotTruncate() {
        let html = HTMLSanitizer.sanitize("""
        <html><body><div>First part of my reply.</div><div>Sent from my iPhone</div><div>Second part after the signature.</div></body></html>
        """, stripQuotes: true).html
        XCTAssertTrue(html.contains("First part"))
        XCTAssertTrue(html.contains("Second part"))
        XCTAssertFalse(html.contains("Sent from my iPhone"))
    }

    // Gmail replies: the whole .gmail_quote container (attribution included)
    // collapses behind one chip — and never classifies as a forward.
    func test_gmailReplyCollapsesAsOneChip() {
        let html = HTMLSanitizer.sanitize("""
        <html><body><div dir="ltr">My reply text.</div><div class="gmail_quote"><div class="gmail_attr">On Mon, Jul 14, 2026 at 9:26 AM Matt Blum wrote:</div><blockquote class="gmail_quote"><div>Quoted text.</div></blockquote></div></body></html>
        """, stripQuotes: true).html
        assertVisible("My reply text", in: html)
        assertCollapsed("Quoted text", in: html)
        XCTAssertFalse(html.contains("vireo-forward-card"), "a Gmail reply-quote is not a forward")
        // ONE wrapper: the nested blockquote travels inside the outer chip.
        XCTAssertEqual(html.components(separatedBy: "<details class=\"vireo-quote\"").count - 1, 1)
    }

    // An attribution mentioned mid-prose (not alone on its line/element) is
    // content, not a quote marker.
    func test_attributionInsideProseIsKept() {
        let html = HTMLSanitizer.sanitize("""
        <html><body><div>Remember when, on Monday, Alec wrote: that long rant about amps? Anyway, rehearsal is at 6.</div></body></html>
        """, stripQuotes: true).html
        XCTAssertTrue(html.contains("rehearsal is at 6"))
        XCTAssertFalse(html.contains("<details"), "prose must not collapse")
    }
}

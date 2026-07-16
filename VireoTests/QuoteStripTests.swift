import XCTest
@testable import Vireo

/// Quote-stripping in the reader. Field find 2026-07-16 ("teen band" thread):
/// iPhone Mail pasted the quoted message as bare `<div>`s after the
/// "On … wrote:" attribution — NO `<blockquote type=cite>`, no container any
/// selector could catch — so Matt's own reply rendered fully inside the
/// newest message's block. The fix: when an attribution line is NOT followed
/// by a marked quote container, everything after it is the quote.
final class QuoteStripTests: XCTestCase {

    // Trimmed shape of the real offender (iPhone Mail 23F77): reply text,
    // signature div, attribution div, then the whole quoted message in a bare
    // <div dir="ltr"> — inner blockquotes are deeper quote layers.
    private let unmarkedIPhoneReply = """
    <html><body dir="auto">Thank you for the effort here, Matt. Louis is at a camp this week.<br id="lineBreakAtBeginningOfSignature"><div dir="ltr">Chrisanne DuPuis</div><div dir="ltr"><br>On Jul 14, 2026, at 9:26 AM, Matt Blum &lt;matt@mattblum.com&gt; wrote:<br><br></div><div dir="ltr">\u{FEFF}<div>Hello!</div><div><br></div><div>Here is the scheduling poll: <a href="https://example.com/poll">link</a></div><div>Matt</div><div>On Jul 5, 2026 at 8:06 AM, Kirk wrote:</div><blockquote><div>612-555-5854 Kirk</div></blockquote></div></body></html>
    """

    func test_unmarkedIPhoneQuoteIsStripped() {
        let html = HTMLSanitizer.sanitize(unmarkedIPhoneReply, stripQuotes: true).html
        XCTAssertTrue(html.contains("Thank you for the effort here"))
        XCTAssertTrue(html.contains("Chrisanne DuPuis"))
        XCTAssertFalse(html.contains("wrote:"))
        XCTAssertFalse(html.contains("Hello!"))
        XCTAssertFalse(html.contains("scheduling poll"))
        XCTAssertFalse(html.contains("Kirk"))
    }

    func test_unmarkedQuote_originalModeStripToo() {
        let html = HTMLSanitizer.stripQuotesHTML(unmarkedIPhoneReply)
        XCTAssertTrue(html.contains("Thank you for the effort here"))
        XCTAssertFalse(html.contains("Hello!"))
    }

    // A marked (well-formed) Apple Mail reply must keep working exactly as
    // before: attribution + blockquote both removed by the existing passes.
    func test_markedAppleMailQuoteStillStripped() {
        let html = HTMLSanitizer.sanitize("""
        <html><body dir="auto"><div>Sounds good, see you there.</div><div><br>On Jul 14, 2026, at 9:26 AM, Matt Blum wrote:<br><br></div><blockquote type="cite"><div>Original message text.</div></blockquote></body></html>
        """, stripQuotes: true).html
        XCTAssertTrue(html.contains("Sounds good"))
        XCTAssertFalse(html.contains("wrote:"))
        XCTAssertFalse(html.contains("Original message text"))
    }

    // Bottom-posted reply: the author's real content FOLLOWS the marked quote.
    // Truncation must not fire (the container pass owns marked quotes), so the
    // answer below the blockquote survives.
    func test_bottomPostedReplySurvives() {
        let html = HTMLSanitizer.sanitize("""
        <html><body><div>On Jul 14, 2026, at 9:26 AM, Matt Blum wrote:</div><blockquote type="cite"><div>Can you make Thursday?</div></blockquote><div>Yes — Thursday works great for us.</div></body></html>
        """, stripQuotes: true).html
        XCTAssertTrue(html.contains("Thursday works great"))
        XCTAssertFalse(html.contains("Can you make Thursday"))
        XCTAssertFalse(html.contains("wrote:"))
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

    // Gmail replies keep their one-pass container behavior: the attribution
    // lives INSIDE .gmail_quote, so truncation must defer to the selector pass.
    func test_gmailQuoteUnchanged() {
        let html = HTMLSanitizer.sanitize("""
        <html><body><div dir="ltr">My reply text.</div><div class="gmail_quote"><div class="gmail_attr">On Mon, Jul 14, 2026 at 9:26 AM Matt Blum wrote:</div><blockquote class="gmail_quote"><div>Quoted text.</div></blockquote></div></body></html>
        """, stripQuotes: true).html
        XCTAssertTrue(html.contains("My reply text"))
        XCTAssertFalse(html.contains("Quoted text"))
        XCTAssertFalse(html.contains("wrote:"))
    }

    // An attribution mentioned mid-prose (not alone on its line/element) is
    // content, not a quote marker.
    func test_attributionInsideProseIsKept() {
        let html = HTMLSanitizer.sanitize("""
        <html><body><div>Remember when, on Monday, Alec wrote: that long rant about amps? Anyway, rehearsal is at 6.</div></body></html>
        """, stripQuotes: true).html
        XCTAssertTrue(html.contains("rehearsal is at 6"))
    }
}

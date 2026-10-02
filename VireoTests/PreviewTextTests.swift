import XCTest
@testable import Vireo

/// The list preview shows THIS message's own words — never the quoted history
/// under it. Field report 2026-10-02: every expanded child row of a 10-message
/// thread ended in the attribution of the message it answered ("…See you soon
/// On Fri, Oct 2, 2026 at 8:52 AM Matt Blum <matt@mattblum.com> wrote:").
/// Samples below are shaped after real client output.
final class PreviewTextTests: XCTestCase {

    // MARK: - Flattened (whitespace-collapsed) text — stored snippets

    func testFlattened_gmailAttributionIsCut() {
        let s = "Thanks Matt, no need to bring coffees. See you soon On Fri, Oct 2, 2026 at 8:52 AM Matt Blum <matt@mattblum.com> wrote: > Hi Ana, > Should I bring coffee?"
        XCTAssertEqual(PreviewText.stripFlattened(s), "Thanks Matt, no need to bring coffees. See you soon")
    }

    func testFlattened_appleMailAttributionIsCut() {
        let s = "Sounds good. On Aug 24, 2026, at 9:26 AM, Jane Doe <jane@example.com> wrote: Can we move it?"
        XCTAssertEqual(PreviewText.stripFlattened(s), "Sounds good.")
    }

    func testFlattened_frenchAttributionIsCut() {
        let s = "Parfait, merci ! Le ven. 2 oct. 2026 à 08:52, Matt Blum <matt@mattblum.com> a écrit : > Bonjour"
        XCTAssertEqual(PreviewText.stripFlattened(s), "Parfait, merci !")
    }

    func testFlattened_germanAttributionIsCut() {
        let s = "Passt, bis morgen. Am 02.10.2026 um 08:52 schrieb Matt Blum <matt@mattblum.com>: > Hallo"
        XCTAssertEqual(PreviewText.stripFlattened(s), "Passt, bis morgen.")
    }

    func testFlattened_outlookHeaderBlockIsCut() {
        let s = "Approved, go ahead. ________________________________ From: Matt Blum <matt@mattblum.com> Sent: Friday, October 2, 2026 8:52 AM To: Ana Subject: Re: Budget"
        XCTAssertEqual(PreviewText.stripFlattened(s), "Approved, go ahead.")
    }

    func testFlattened_originalMessageSeparatorIsCut() {
        let s = "See attached. -----Original Message----- From: Bob Sent: Monday"
        XCTAssertEqual(PreviewText.stripFlattened(s), "See attached.")
    }

    func testFlattened_ordinaryOnSentenceSurvives() {
        // "On" + "wrote:" without a date in between is prose, not an attribution.
        let s = "On reflection, the author wrote: this is fine."
        XCTAssertEqual(PreviewText.stripFlattened(s), s)
    }

    func testFlattened_nearestOnWins() {
        // An earlier "On …" sentence must not swallow the real message.
        let s = "On Monday I'll call you. Bye On Fri, Oct 2, 2026 at 8:52 AM Matt wrote: old"
        XCTAssertEqual(PreviewText.stripFlattened(s), "On Monday I'll call you. Bye")
    }

    func testFlattened_pureQuoteFallsBackToOriginal() {
        // Nothing of its own (a bare forward/quote) — show something, not blank.
        let s = "On Fri, Oct 2, 2026 at 8:52 AM Matt Blum <matt@mattblum.com> wrote: > hi"
        XCTAssertEqual(PreviewText.stripFlattened(s), s)
    }

    func testFlattened_plainTextUntouched() {
        let s = "Lunch at 12:30 tomorrow? I can book the table."
        XCTAssertEqual(PreviewText.stripFlattened(s), s)
    }

    // MARK: - Line-based text — bodies in hand (reader / thread previews)

    func testLines_wrappedGmailAttributionAndQuotes() {
        let body = """
        Thanks Matt, no need to bring coffees. See you soon

        On Fri, Oct 2, 2026 at 8:52 AM Matt Blum <matt@mattblum.com>
        wrote:

        > Hi Ana,
        > Should I bring coffee?
        """
        XCTAssertEqual(PreviewText.ownContribution(body),
                       "Thanks Matt, no need to bring coffees. See you soon")
    }

    func testLines_interleavedQuoteLinesDrop() {
        let body = """
        > Can you do Tuesday?
        Yes, Tuesday works.
        > And the room?
        Room 4.
        """
        XCTAssertEqual(PreviewText.ownContribution(body), "Yes, Tuesday works.\nRoom 4.")
    }

    func testLines_outlookFromSentBlock() {
        let body = """
        Approved.

        From: Matt Blum <matt@mattblum.com>
        Sent: Friday, October 2, 2026 8:52 AM
        To: Ana <ana@example.com>
        Subject: Budget
        """
        XCTAssertEqual(PreviewText.ownContribution(body), "Approved.")
    }

    func testLines_spanishAndItalianAttributions() {
        XCTAssertEqual(PreviewText.ownContribution("Vale.\nEl vie, 2 oct 2026 a las 8:52, Matt <m@x.com> escribió:\n> hola"), "Vale.")
        XCTAssertEqual(PreviewText.ownContribution("Va bene.\nIl giorno ven 2 ott 2026 alle 08:52 Matt <m@x.com> ha scritto:\n> ciao"), "Va bene.")
    }

    func testLines_fromLineWithoutHeadersSurvives() {
        // A sentence that merely starts with "From:" isn't an Outlook header block.
        let body = "From: the team, thanks for a great quarter.\nSee you Monday."
        XCTAssertEqual(PreviewText.ownContribution(body), body)
    }

    // MARK: - HTML quote containers

    func testHTML_gmailQuoteContainerIsDropped() {
        let html = """
        <div dir="ltr">Works for me.</div><br><div class="gmail_quote"><div dir="ltr" class="gmail_attr">On Mon, Aug 24, 2026 at 9:26 AM Jane &lt;jane@example.com&gt; wrote:<br></div><blockquote class="gmail_quote"><div>Thursday instead?</div></blockquote></div>
        """
        let out = PreviewText.stripQuoteMarkup(html)
        XCTAssertTrue(out.contains("Works for me."))
        XCTAssertFalse(out.contains("Thursday"))
        XCTAssertFalse(out.contains("wrote:"))
    }

    func testHTML_blockquoteIsDropped() {
        let html = "<div>Sounds good.</div><div>On Aug 24, 2026, at 9:26 AM, Jane wrote:</div><blockquote type=\"cite\"><div>Old</div></blockquote>"
        let out = PreviewText.stripQuoteMarkup(html)
        XCTAssertFalse(out.contains("Old"))
        XCTAssertTrue(out.contains("Sounds good."))
    }
}

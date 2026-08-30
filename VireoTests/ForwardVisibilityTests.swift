import XCTest
@testable import Vireo

/// 0.0.70 — forwarded content is never invisible. A beta user opened a
/// forward whose cover note said "How does this look?" and saw nothing else:
/// quote-stripping deleted the forwarded payload because forwards ship inside
/// the same containers as reply-quotes. These tests pin the fix end to end:
///
/// - E1: quotes COLLAPSE behind a `<details class="vireo-quote">` chip, never
///   delete (QuoteStripTests pins the reply-side semantics).
/// - E2: per-client forward fixtures render as a visible "Forwarded message"
///   card with a From/Date/Subject mini-header when parseable — and genuine
///   reply-quotes must NOT classify as forwards.
/// - E3: the proportionality guard pre-expands a chip that IS the message.
/// - E4: Original mode renders raw — no stripping, no chips.
/// - E5: message/rfc822 (.eml) attachments parse and render as inline cards.
/// - E6: plaintext parity — a forward marker protects its tail.
final class ForwardVisibilityTests: XCTestCase {

    // MARK: - Fixtures (realistic minimal shapes of each client's forward markup)

    /// Apple Mail: cover note, "Begin forwarded message:" sibling div, then
    /// the forwarded message in a `<blockquote type=cite>` with a bold header
    /// block.
    private let appleMailForward = """
    <html><body dir="auto"><div dir="ltr">How does this look?</div><div dir="ltr"><br></div><div>Begin forwarded message:</div><br class="Apple-interchange-newline"><blockquote type="cite"><div style="margin:0"><span><b>From: </b></span><span>Jane Designer &lt;jane@studio.example&gt;<br></span></div><div style="margin:0"><span><b>Subject: </b></span><span>Homepage mockups<br></span></div><div style="margin:0"><span><b>Date: </b></span><span>August 24, 2026 at 10:02:17 AM CDT<br></span></div><div style="margin:0"><span><b>To: </b></span><span>Client &lt;client@corp.example&gt;<br></span></div><br><div>Here are the mockups we discussed. The hero image needs your eye before Friday.</div></blockquote></body></html>
    """

    /// Gmail: cover note, then `.gmail_quote` whose own text STARTS with the
    /// dashed forwarded-message marker.
    private let gmailForward = """
    <html><body><div dir="ltr">Passing this along.</div><br><div class="gmail_quote"><div dir="ltr" class="gmail_attr">---------- Forwarded message ---------<br>From: <b>Sam Vendor</b> &lt;sam@vendor.example&gt;<br>Date: Mon, Aug 24, 2026 at 9:14 AM<br>Subject: Updated invoice<br>To: Matt Blum &lt;matt@mattblum.com&gt;<br></div><br><br><div dir="ltr">Invoice attached — net thirty as agreed.</div></div></body></html>
    """

    /// Outlook: the `divRplyFwdMsg` header container; the forwarded body
    /// follows as a SIBLING.
    private let outlookForward = """
    <html><body dir="ltr"><div>FYI.</div><hr><div id="divRplyFwdMsg" dir="ltr"><font face="Calibri"><b>From:</b> Dana Ops &lt;dana@corp.example&gt;<br><b>Sent:</b> Monday, August 24, 2026 9:14 AM<br><b>To:</b> Matt Blum &lt;matt@mattblum.com&gt;<br><b>Subject:</b> Quarterly numbers</font><div>&nbsp;</div></div><div>Please see the sheet attached; the numbers are final.</div></body></html>
    """

    /// Thunderbird: `.moz-forward-container` (not a quote selector) — nothing
    /// collapses, the payload is simply visible.
    private let thunderbirdForward = """
    <html><body><p>FYI below.</p><div class="moz-forward-container"><br><br>-------- Forwarded Message --------<table class="moz-email-headers-table"><tbody><tr><th>Subject: </th><td>Server maintenance window</td></tr><tr><th>Date: </th><td>Mon, 24 Aug 2026 08:00:00 -0500</td></tr><tr><th>From: </th><td>Ops &lt;ops@host.example&gt;</td></tr><tr><th>To: </th><td>matt@mattblum.com</td></tr></tbody></table><br><br><p>The maintenance window is Saturday 02:00 to 04:00.</p></div></body></html>
    """

    /// Yahoo: `.yahoo_quoted` whose text starts with Yahoo's dashed marker.
    private let yahooForward = """
    <html><body><div>Sending this over.</div><div class="yahoo_quoted"><div>----- Forwarded Message -----</div><div><b>From:</b> Lee &lt;lee@yahoo.example&gt;</div><div><b>To:</b> matt@mattblum.com</div><div><b>Sent:</b> Monday, August 24, 2026 at 07:12:44 PM CDT</div><div><b>Subject:</b> Grandma's recipe</div><div><br></div><div>Two cups flour, one egg, and patience.</div></div></body></html>
    """

    // MARK: - E2: forward fixtures render their payload visibly, as a card

    func test_appleMailForward_rendersAsCard_withMiniHeader() {
        let html = HTMLSanitizer.sanitize(appleMailForward, stripQuotes: true).html
        XCTAssertTrue(html.contains("How does this look?"))
        XCTAssertTrue(html.contains("vireo-forward-card"))
        XCTAssertTrue(html.contains("Forwarded message"))
        XCTAssertTrue(html.contains("hero image needs your eye"), "the payload must be visible, not collapsed")
        XCTAssertFalse(html.contains("<details"), "a forward must not collapse")
        // Mini-header parsed from the attribution block (acceptance #6).
        XCTAssertTrue(html.contains("From: Jane Designer"))
        XCTAssertTrue(html.contains("Subject: Homepage mockups"))
        // The marker line is absorbed — the card label replaces it.
        XCTAssertFalse(html.contains("Begin forwarded message:"))
    }

    func test_gmailForward_rendersAsCard_withMiniHeader() {
        let html = HTMLSanitizer.sanitize(gmailForward, stripQuotes: true).html
        XCTAssertTrue(html.contains("Passing this along."))
        XCTAssertTrue(html.contains("vireo-forward-card"))
        XCTAssertTrue(html.contains("net thirty as agreed"))
        XCTAssertFalse(html.contains("<details"))
        XCTAssertTrue(html.contains("From: Sam Vendor"))
        XCTAssertTrue(html.contains("Subject: Updated invoice"))
    }

    func test_inlineForwardCard_carriesOpenLink_throughClean() {
        // The open link is generated BEFORE the clean pass — this pins the
        // a[href] class + pmfwd protocol whitelist entries that let it survive.
        let html = HTMLSanitizer.sanitize(gmailForward, stripQuotes: true).html
        XCTAssertTrue(html.contains("pmfwd:0"), "first card in document order gets index 0")
        XCTAssertTrue(html.contains("vireo-forward-open"))
        XCTAssertTrue(html.contains("Open in New Window"))
    }

    func test_forwardCardContent_extractsTheCard_byIndex() {
        let built = HTMLSanitizer.sanitize(gmailForward, stripQuotes: true).html
        let inner = HTMLSanitizer.forwardCardContent(inBuiltHTML: built, at: 0)
        let unwrapped = inner ?? ""
        XCTAssertTrue(unwrapped.contains("net thirty as agreed"), "the payload is the page")
        XCTAssertFalse(unwrapped.contains("vireo-forward-label"), "card chrome stripped")
        XCTAssertFalse(unwrapped.contains("pmfwd:"), "no open link inside the window")
        // A bogus index (e.g. a sender-authored pmfwd link) extracts nothing.
        XCTAssertNil(HTMLSanitizer.forwardCardContent(inBuiltHTML: built, at: 7))
    }

    func test_outlookForward_divRplyFwdMsg_rendersAsCard() {
        let html = HTMLSanitizer.sanitize(outlookForward, stripQuotes: true).html
        XCTAssertTrue(html.contains("vireo-forward-card"))
        XCTAssertTrue(html.contains("From: Dana Ops"))
        XCTAssertTrue(html.contains("numbers are final"), "the sibling body must stay visible")
        XCTAssertFalse(html.contains("<details"))
    }

    func test_outlookReply_reSubject_collapsesInsteadOfCarding() throws {
        // Outlook uses the SAME divRplyFwdMsg container for replies and
        // forwards — 0.0.71 field find: every Outlook reply in a Re: thread
        // rendered as a fully-visible "Forwarded message" card. A Re:
        // subject means reply quoting: collapse chip, no card.
        let outlookReply = """
        <html><body dir="ltr"><div>Are you looking for flexibility on the days onsite? Let me know if you want to hop on a call Monday to hash this out, and hope you have a good weekend.</div><hr><div id="divRplyFwdMsg" dir="ltr"><font face="Calibri"><b>From:</b> Matt Blum &lt;matt@mattblum.com&gt;<br><b>Sent:</b> Friday, August 28, 2026 5:06 PM<br><b>To:</b> Dylan Cole &lt;dcole@corp.example&gt;<br><b>Subject:</b> Re: Digital Product Engineer Opportunities</font><div>&nbsp;</div></div><div>Potentially, yes. The only complication would be the on-site part.</div></body></html>
        """
        let html = HTMLSanitizer.sanitize(outlookReply, stripQuotes: true,
                                          subject: "Re: Digital Product Engineer Opportunities").html
        XCTAssertFalse(html.contains("vireo-forward-card"), "a Re: thread is not a forward")
        XCTAssertTrue(html.contains("<details"), "the quoted layer folds behind the chip")
        // The quoted body follows the header as a SIBLING — it must travel
        // INTO the fold (a header-only fold left the whole chain visible).
        let detailsStart = try XCTUnwrap(html.range(of: "<details"))
        let detailsEnd = try XCTUnwrap(html.range(of: "</details>"))
        let quoted = try XCTUnwrap(html.range(of: "Potentially, yes"))
        XCTAssertTrue(detailsStart.lowerBound < quoted.lowerBound
                      && quoted.upperBound < detailsEnd.lowerBound,
                      "quoted content is preserved inside the chip, one click away")
        // Outlook's own <hr> separator is absorbed — the chip draws its rule.
        XCTAssertFalse(html.contains("<hr"))
        // The cover text is a real reply (>30 chars): the chip stays closed.
        XCTAssertFalse(html.contains("open"), "chip renders closed for a substantial reply")
    }

    func test_thunderbirdForward_payloadStaysVisible() {
        let html = HTMLSanitizer.sanitize(thunderbirdForward, stripQuotes: true).html
        XCTAssertTrue(html.contains("maintenance window is Saturday"))
        XCTAssertFalse(html.contains("<details"), "no quote container here — nothing to collapse")
    }

    func test_yahooForward_rendersAsCard() {
        let html = HTMLSanitizer.sanitize(yahooForward, stripQuotes: true).html
        XCTAssertTrue(html.contains("vireo-forward-card"))
        XCTAssertTrue(html.contains("flour, one egg"))
        XCTAssertFalse(html.contains("<details"))
    }

    func test_subjectFwdPrefix_classifiesAnyQuoteContainerAsForward() {
        let html = HTMLSanitizer.sanitize(
            "<html><body><div>See below.</div><blockquote type=\"cite\"><div>The original announcement text.</div></blockquote></body></html>",
            stripQuotes: true, subject: "Fwd: Announcement").html
        XCTAssertTrue(html.contains("vireo-forward-card"))
        XCTAssertTrue(html.contains("original announcement text"))
        XCTAssertFalse(html.contains("<details"))
    }

    func test_subjectPrefix_variants() {
        XCTAssertTrue(HTMLSanitizer.subjectIndicatesForward("Fwd: hello"))
        XCTAssertTrue(HTMLSanitizer.subjectIndicatesForward("FW: hello"))
        XCTAssertTrue(HTMLSanitizer.subjectIndicatesForward("Fw: hello"))
        XCTAssertTrue(HTMLSanitizer.subjectIndicatesForward("  fwd: hello"))
        XCTAssertFalse(HTMLSanitizer.subjectIndicatesForward("Forward planning"))
        XCTAssertFalse(HTMLSanitizer.subjectIndicatesForward("Re: Fwd: hello"))
        XCTAssertFalse(HTMLSanitizer.subjectIndicatesForward(""))
    }

    // MARK: - E2 negatives: genuine reply-quotes must NOT classify as forwards

    func test_appleMailReply_isNotAForward() {
        let html = HTMLSanitizer.sanitize("""
        <html><body><div>Sounds good.</div><div>On Aug 24, 2026, at 9:26 AM, Jane wrote:</div><blockquote type="cite"><div>Can we move the meeting?</div></blockquote></body></html>
        """, stripQuotes: true).html
        XCTAssertFalse(html.contains("vireo-forward-card"))
        XCTAssertTrue(html.contains("<details"), "a reply-quote collapses")
        XCTAssertTrue(html.contains("Can we move the meeting?"), "collapsed, not deleted")
    }

    func test_gmailReply_isNotAForward() {
        let html = HTMLSanitizer.sanitize("""
        <html><body><div dir="ltr">Works for me.</div><div class="gmail_quote"><div class="gmail_attr">On Mon, Aug 24, 2026 at 9:26 AM Jane wrote:</div><blockquote class="gmail_quote"><div>Thursday instead?</div></blockquote></div></body></html>
        """, stripQuotes: true).html
        XCTAssertFalse(html.contains("vireo-forward-card"))
        XCTAssertTrue(html.contains("<details"))
    }

    func test_yahooReply_isNotAForward() {
        let html = HTMLSanitizer.sanitize("""
        <html><body><div>Agreed.</div><div class="yahoo_quoted"><div>On Monday, August 24, 2026, 9:26 AM, Jane Doe &lt;jane@yahoo.example&gt; wrote:</div><blockquote><div>Old text here.</div></blockquote></div></body></html>
        """, stripQuotes: true).html
        XCTAssertFalse(html.contains("vireo-forward-card"))
        XCTAssertTrue(html.contains("<details"))
    }

    // MARK: - E3: proportionality guard

    func test_guardConstants() {
        // 30, not 200: a short-but-real reply over a long chain is the most
        // common reply shape — 200 pre-expanded nearly every one of them,
        // defeating the chip (0.0.71 retune). Only a near-empty survivor
        // means the quote IS the message.
        XCTAssertEqual(HTMLSanitizer.quoteGuardMinSurvivorChars, 30)
        XCTAssertEqual(HTMLSanitizer.quoteGuardDominanceRatio, 2)
    }

    func test_shortRealReply_overLongChainWithImages_staysClosed() {
        // The 0.0.70 field find: a one-liner reply ("No worries — thanks for
        // thinking of me!") atop a five-message recruiter chain whose
        // signature carries logo images. The old 200-char bar plus the
        // hasImage trigger force-opened it; a ~100-char reply is a real
        // message and the chip must stay closed.
        let chain = String(repeating: "Position overview and a long quoted back-and-forth about the role. ", count: 20)
        let html = HTMLSanitizer.sanitize("""
        <html><body><div>No worries - yeah I've just been doing remote work for too long to drive to Eagan :) Thanks for thinking of me!</div>\
        <blockquote type="cite"><div>\(chain)</div><img src="cid:logo@x" width="60"></blockquote></body></html>
        """, stripQuotes: true).html
        XCTAssertTrue(html.contains("<details"))
        // Mirror of test_dominantQuote's positive check: no content word here
        // contains "open", so its absence proves the chip rendered closed.
        XCTAssertFalse(html.contains("open"),
                       "a real reply, however short, keeps the quote folded")
    }

    func test_dominantQuote_rendersPreExpanded() {
        let big = String(repeating: "The unknown client pasted the whole forwarded body here. ", count: 8)
        let html = HTMLSanitizer.sanitize(
            "<html><body><div>FYI</div><blockquote><div>\(big)</div></blockquote></body></html>",
            stripQuotes: true).html
        XCTAssertTrue(html.contains("<details"), "still a chip — just pre-expanded")
        XCTAssertTrue(html.contains("open"), "survivor is 3 chars; the quote IS the message: \(html.prefix(200))")
    }

    func test_substantialCoverNote_keepsChipClosed() {
        let note = String(repeating: "A real cover note with plenty to say about the situation. ", count: 5)
        let html = HTMLSanitizer.sanitize(
            "<html><body><div>\(note)</div><blockquote><div>Short quoted line.</div></blockquote></body></html>",
            stripQuotes: true).html
        XCTAssertTrue(html.contains("<details"))
        XCTAssertFalse(html.contains("<details class=\"vireo-quote\" open"),
                       "a ~290-char survivor keeps the chip closed")
    }

    func test_quoteCarryingAnImage_rendersPreExpanded() {
        let html = HTMLSanitizer.sanitize(
            "<html><body><div>See attached</div><blockquote><div>pic</div><img src=\"cid:photo@x\" width=\"200\"></blockquote></body></html>",
            stripQuotes: true).html
        XCTAssertTrue(html.contains("<details"))
        XCTAssertTrue(html.contains("open"), "a short survivor + an image in the chip → pre-expanded")
        XCTAssertTrue(html.contains("cid:photo@x"))
    }

    // MARK: - E4: Original mode is truly raw

    private func htmlMessage(_ body: String, subject: String = "Test") -> ParsedMessage {
        ParsedMessage(id: "fv-\(UUID().uuidString)",
                      from: EmailAddress(name: "Jane", address: "jane@studio.example"),
                      to: [], cc: [], subject: subject,
                      date: Date(timeIntervalSince1970: 86_400), tags: [],
                      body: body, isHTML: true)
    }

    func test_originalMode_rendersRaw_noChipsNoCards() {
        let body = "<div>Reply.</div><blockquote type=\"cite\"><div>History.</div></blockquote>"
        let m = htmlMessage(body)
        // E4: both single-message and thread Original pass stripQuotes: false.
        let original = ReaderHTML.built(m, reader: false, stripQuotes: false, loadRemote: false)
        XCTAssertTrue(original.contains("History."))
        XCTAssertFalse(original.contains("<details"))
        XCTAssertFalse(original.contains("vireo-forward-card"))
        XCTAssertFalse(original.contains("vireo-quote"))
    }

    func test_readerMode_collapses_endToEnd() {
        let body = "<div>Reply.</div><blockquote type=\"cite\"><div>History goes here at some length so it dominates.</div></blockquote>"
        let m = htmlMessage(body)
        let reader = ReaderHTML.built(m, reader: true, stripQuotes: true, loadRemote: false)
        XCTAssertTrue(reader.contains("<details"))
        XCTAssertTrue(reader.contains("History goes here"))
    }

    func test_readerMode_subjectDrivesForwardCard_endToEnd() {
        let body = "<div>Look at this.</div><blockquote type=\"cite\"><div>The payload text.</div></blockquote>"
        let m = htmlMessage(body, subject: "Fwd: designs")
        let reader = ReaderHTML.built(m, reader: true, stripQuotes: true, loadRemote: false)
        XCTAssertTrue(reader.contains("vireo-forward-card"))
        XCTAssertTrue(reader.contains("The payload text."))
        XCTAssertFalse(reader.contains("<details"))
    }

    // MARK: - E6: plaintext parity

    func test_plaintextSplit_forwardMarkerProtectsTail() {
        let text = """
        FYI — see below.

        ---------- Forwarded message ---------
        From: Jane <jane@studio.example>
        Date: Mon, Aug 24, 2026
        Subject: Mockups
        To: matt@mattblum.com

        Here are the mockups.
        > an embedded quoted line
        """
        let split = HTMLSanitizer.splitPlaintextForDisplay(text)
        XCTAssertEqual(split.visible, "FYI — see below.")
        XCTAssertNil(split.collapsed)
        let fwd = try! XCTUnwrap(split.forwarded)
        XCTAssertTrue(fwd.contains("Here are the mockups."))
        XCTAssertTrue(fwd.contains("> an embedded quoted line"),
                      "everything from the marker on is protected — reply heuristics stop")
    }

    func test_plaintextSplit_replyTailCollapses() {
        let text = "Thanks!\n\nOn Aug 24, 2026, Jane wrote:\n> old text\n> more old text"
        let split = HTMLSanitizer.splitPlaintextForDisplay(text)
        XCTAssertEqual(split.visible, "Thanks!")
        XCTAssertNil(split.forwarded)
        XCTAssertTrue(split.collapsed?.contains("old text") == true)
    }

    func test_plaintextSplit_noMarkersMeansAllVisible() {
        let text = "Just a normal message.\nWith two lines."
        let split = HTMLSanitizer.splitPlaintextForDisplay(text)
        XCTAssertEqual(split.visible, text)
        XCTAssertNil(split.forwarded)
        XCTAssertNil(split.collapsed)
    }

    func test_plaintextSplit_beginForwardedMessageLine() {
        let text = "Cover.\n\nBegin forwarded message:\nFrom: A <a@x.example>\n\nPayload."
        let split = HTMLSanitizer.splitPlaintextForDisplay(text)
        XCTAssertEqual(split.visible, "Cover.")
        XCTAssertTrue(split.forwarded?.contains("Payload.") == true)
    }

    func test_plaintextDisplayHTML_forwardCardWithMiniHeader() {
        let text = "FYI.\n\n---------- Forwarded message ---------\nFrom: Jane <jane@studio.example>\nDate: Mon, Aug 24, 2026\nSubject: Mockups\n\nHere are the mockups."
        let html = ReaderHTML.plaintextDisplayHTML(text)
        XCTAssertTrue(html.contains("vireo-forward-card"))
        XCTAssertTrue(html.contains("Forwarded message"))
        XCTAssertTrue(html.contains("Here are the mockups."))
        XCTAssertTrue(html.contains("From: Jane"))
        XCTAssertFalse(html.contains("<details"))
    }

    func test_plaintextDisplayHTML_quotedForwardWithoutMarker_preExpands() {
        // The `>`-quoted forward with no marker: collapses, but the guard
        // pre-expands it (the survivor is one short line).
        let quoted = (1...12).map { "> forwarded line number \($0) with some real words in it" }
            .joined(separator: "\n")
        let html = ReaderHTML.plaintextDisplayHTML("See below.\n" + quoted)
        XCTAssertTrue(html.contains("<details class=\"vireo-quote\" open>"))
        XCTAssertTrue(html.contains("forwarded line number 12"))
    }

    func test_plaintextDisplayHTML_replyTailStaysClosedBehindChip() {
        let note = String(repeating: "A substantial cover note sentence with plenty of words. ", count: 5)
        let html = ReaderHTML.plaintextDisplayHTML(note + "\nOn Aug 24, 2026, Jane wrote:\n> short")
        XCTAssertTrue(html.contains("<details class=\"vireo-quote\">"))
        XCTAssertFalse(html.contains("<details class=\"vireo-quote\" open>"))
        XCTAssertTrue(html.contains("Show quoted message"))
    }

    // MARK: - E5: message/rfc822 attachments

    func test_rfc822Part_getsChipAndEmbeddedPart_neverDescends() {
        let parts: [Any] = [
            ["id": 1, "content-type": "text/plain", "content": "cover note"] as [String: Any],
            ["id": 2, "content-type": "message/rfc822", "filename": "design review.eml",
             "content": [
                ["id": 3,
                 "headers": ["From": "jane@studio.example", "Subject": "Mockups"],
                 "body": [
                    ["id": 4, "content-type": "text/html", "content": "<p>x</p>"] as [String: Any],
                    ["id": 5, "content-type": "application/pdf", "filename": "inner.pdf"] as [String: Any],
                 ]] as [String: Any],
             ]] as [String: Any],
        ]
        let chips = NotmuchClient.attachments(from: parts)
        XCTAssertEqual(chips.map(\.partID), [2], "the .eml chips; the inner message's parts do NOT")
        XCTAssertEqual(chips.first?.filename, "design review.eml")
        XCTAssertEqual(chips.first?.mimeType, "message/rfc822")
        let embedded = NotmuchClient.embeddedMessageParts(from: parts)
        XCTAssertEqual(embedded.map(\.partID), [2])
        XCTAssertEqual(embedded.first?.filename, "design review.eml")
    }

    func test_rfc822Part_withoutFilename_synthesizesChipName() {
        let parts: [Any] = [["id": 2, "content-type": "message/rfc822",
                             "content": [] as [Any]] as [String: Any]]
        XCTAssertEqual(NotmuchClient.attachments(from: parts).first?.filename, "forwarded-message.eml")
    }

    func test_emlParser_plainMessage() {
        let raw = "From: Jane <jane@studio.example>\r\nDate: Mon, 24 Aug 2026 10:02:17 -0500\r\nSubject: Mockups\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nHere are the mockups.\r\nSecond line."
        let e = try! XCTUnwrap(EmbeddedMessageParser.parse(Data(raw.utf8), partID: 2))
        XCTAssertTrue(e.from.contains("Jane"))
        XCTAssertEqual(e.subject, "Mockups")
        XCTAssertFalse(e.isHTML)
        XCTAssertTrue(e.body.contains("Here are the mockups."))
        XCTAssertTrue(e.body.contains("Second line."))
        XCTAssertTrue(e.attachmentNames.isEmpty)
    }

    func test_emlParser_base64HTMLBody() {
        let inner = "<p>Hello <b>bold</b> world</p>"
        let b64 = Data(inner.utf8).base64EncodedString()
        let raw = "From: a@x.example\r\nSubject: T\r\nContent-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n\(b64)"
        let e = try! XCTUnwrap(EmbeddedMessageParser.parse(Data(raw.utf8), partID: 2))
        XCTAssertTrue(e.isHTML)
        XCTAssertEqual(e.body, inner)
    }

    func test_emlParser_multipartPrefersHTML_andListsAttachments() {
        let raw = """
        From: a@x.example
        Subject: With attachment
        Content-Type: multipart/mixed; boundary="XYZ"

        --XYZ
        Content-Type: text/plain; charset=utf-8

        plain fallback
        --XYZ
        Content-Type: text/html; charset=utf-8

        <p>Body here</p>
        --XYZ
        Content-Type: application/pdf; name="deck.pdf"
        Content-Disposition: attachment; filename="deck.pdf"
        Content-Transfer-Encoding: base64

        JVBERi0=
        --XYZ--
        """
        let e = try! XCTUnwrap(EmbeddedMessageParser.parse(Data(raw.utf8), partID: 7))
        XCTAssertTrue(e.isHTML)
        XCTAssertTrue(e.body.contains("<p>Body here</p>"))
        XCTAssertEqual(e.attachmentNames, ["deck.pdf"])
    }

    func test_emlParser_quotedPrintableAndEncodedWords() {
        let raw = "From: =?utf-8?Q?Caf=C3=A9_Crew?= <cafe@x.example>\r\nSubject: =?utf-8?B?w4ltaWdyw6k=?=\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\nCaf=C3=A9 menu =\r\ncontinues here."
        let e = try! XCTUnwrap(EmbeddedMessageParser.parse(Data(raw.utf8), partID: 2))
        XCTAssertTrue(e.from.contains("Café Crew"))
        XCTAssertEqual(e.subject, "Émigré")
        XCTAssertTrue(e.body.contains("Café menu continues here."))
    }

    func test_emlParser_malformedDegradesToNil() {
        XCTAssertNil(EmbeddedMessageParser.parse(Data("not a mail message at all".utf8), partID: 2))
        XCTAssertNil(EmbeddedMessageParser.parse(Data(), partID: 2))
        XCTAssertNil(EmbeddedMessageParser.parse(Data([0xFF, 0xFE, 0x00, 0x01, 0x02]), partID: 2))
        // Headers, but none that make it a MESSAGE.
        XCTAssertNil(EmbeddedMessageParser.parse(Data("X-Random: yes\r\n\r\nbody".utf8), partID: 2))
    }

    func test_embeddedCard_blocksRemoteImages_andRendersHeader() {
        let e = ParsedMessage.EmbeddedMessage(
            partID: 2, from: "Jane <jane@studio.example>", date: "Mon, 24 Aug 2026",
            subject: "Mockups", body: "<p>Look:</p><img src=\"https://tracker.example/pixel.png\" width=\"400\">",
            isHTML: true, attachmentNames: ["deck.pdf"])
        let card = ReaderHTML.forwardCardHTML(for: e)
        XCTAssertTrue(card.contains("vireo-forward-card"))
        XCTAssertTrue(card.contains("Forwarded message"))
        XCTAssertTrue(card.contains("From: Jane"))
        XCTAssertTrue(card.contains("vireo-blocked-img"), "embedded remote images stay blocked")
        XCTAssertFalse(card.contains("tracker.example"))
        XCTAssertTrue(card.contains("deck.pdf"), "nested attachments list as chips")
    }

    func test_embeddedCard_openLink_onlyWhenOpenable() {
        let e = ParsedMessage.EmbeddedMessage(
            partID: 3, from: "Jane <jane@studio.example>", date: "Mon, 24 Aug 2026",
            subject: "Mockups", body: "plain text", isHTML: false, attachmentNames: [])
        let inline = ReaderHTML.forwardCardHTML(for: e, openable: true)
        XCTAssertTrue(inline.contains("href=\"pmembed:3\""), "inline cards open in a window")
        XCTAssertTrue(inline.contains("Open in New Window"))
        let windowed = ReaderHTML.forwardCardHTML(for: e)
        XCTAssertFalse(windowed.contains("pmembed:"),
                       "no open link where there is no window to open from")
        // The window's own render (inner only): content, no card chrome.
        let innerOnly = ReaderHTML.forwardCardInnerHTML(for: e)
        XCTAssertTrue(innerOnly.contains("plain text"))
        XCTAssertFalse(innerOnly.contains("vireo-forward-card"))
        XCTAssertFalse(innerOnly.contains("pmembed:"))
    }

    func test_embeddedCard_appendsInReaderMode_notOriginal() {
        var m = htmlMessage("<div>Carrier body.</div>")
        m.embeddedMessageParts = [.init(partID: 2, filename: "fwd.eml")]
        m.embeddedMessages = [.init(partID: 2, from: "a@x.example", date: "", subject: "Inner",
                                    body: "inner text", isHTML: false, attachmentNames: [])]
        let reader = ReaderHTML.built(m, reader: true, stripQuotes: true, loadRemote: false)
        XCTAssertTrue(reader.contains("vireo-forward-card"))
        XCTAssertTrue(reader.contains("inner text"))
        let original = ReaderHTML.built(m, reader: false, stripQuotes: false, loadRemote: false)
        XCTAssertFalse(original.contains("vireo-forward-card"),
                       "Original mode is raw — the chip is the .eml's surface there")
    }

    // MARK: - Marker classifier units

    func test_forwardMarkerLines() {
        XCTAssertTrue(HTMLSanitizer.isForwardMarkerLine("Begin forwarded message:"))
        XCTAssertTrue(HTMLSanitizer.isForwardMarkerLine("---------- Forwarded message ---------"))
        XCTAssertTrue(HTMLSanitizer.isForwardMarkerLine("----- Forwarded Message -----"))
        XCTAssertTrue(HTMLSanitizer.isForwardMarkerLine("-----Original Message-----"))
        XCTAssertTrue(HTMLSanitizer.isForwardMarkerLine("-------- Weitergeleitete Nachricht --------"))
        XCTAssertFalse(HTMLSanitizer.isForwardMarkerLine("On Aug 24, Jane wrote:"))
        XCTAssertFalse(HTMLSanitizer.isForwardMarkerLine("We forwarded the message to legal."))
    }

    func test_forwardAttributionParse() {
        let a = HTMLSanitizer.parseForwardAttribution(
            in: "From: Jane Designer <jane@studio.example> Subject: Homepage mockups Date: August 24, 2026 To: Client <client@corp.example> Here is the body.")
        XCTAssertEqual(a.from, "Jane Designer <jane@studio.example>")
        XCTAssertEqual(a.subject, "Homepage mockups")
        XCTAssertEqual(a.date, "August 24, 2026")
        XCTAssertTrue(a.isParseable)
        XCTAssertFalse(HTMLSanitizer.parseForwardAttribution(in: "no headers at all in this text").isParseable)
    }
}

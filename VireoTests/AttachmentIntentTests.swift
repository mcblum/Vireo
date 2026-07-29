import XCTest
@testable import Vireo

/// The forgotten-attachment reminder (Matt's ask, .54): a draft that promises a
/// file — "see attached", "here's the PDF" — but stages none should show a
/// reminder band and confirm before sending. Two halves are tested here: the
/// pure phrase detector, and the draft-level predicate that decides whether the
/// promise is actually unkept.
final class AttachmentIntentTests: XCTestCase {

    // MARK: - phrase detection

    private func promised(_ s: String) -> String? { AttachmentIntent.promisedFile(in: s) }

    func test_classicAttachmentPhrasesFire() {
        for text in ["Please find attached the contract.",
                     "See attached.",
                     "I've attached the invoice.",
                     "Attaching the notes now.",
                     "The attachment has the numbers.",
                     "Attached is what we discussed.",
                     "I'm enclosing last month's report.",
                     "Enclosed are the signed forms.",
                     "PFA the deck.",
                     "Attached please find the estimate."] {
            XCTAssertNotNil(promised(text), "should have fired on: \(text)")
        }
    }

    func test_impliedInclusionFires() {
        for text in ["Here's the spreadsheet.",
                     "Here is my resume for the role.",
                     "Here are the screenshots you asked for.",
                     "I've included the PDF.",
                     "Sending you the deck now.",
                     "Sharing the recording from today."] {
            XCTAssertNotNil(promised(text), "should have fired on: \(text)")
        }
    }

    func test_curlyApostropheStillFires() {
        // macOS substitutes a curly apostrophe as the user types — the straight
        // form alone would silently miss every real draft.
        XCTAssertNotNil(promised("Here\u{2019}s the file."))
        XCTAssertNotNil(promised("I\u{2019}ve included the report."))
    }

    func test_ordinaryProseDoesNotFire() {
        for text in ["Sounds good, see you Tuesday.",
                     "I'm attached to the original layout, honestly.",
                     "She got attached to the puppy immediately.",
                     "Here's what I think we should do.",
                     "Here are a few thoughts before the meeting.",
                     "Sending good vibes your way.",
                     "Let's discuss the report on Thursday."] {
            XCTAssertNil(promised(text), "should NOT have fired on: \(text)")
        }
    }

    func test_attachedToThisEmailIsStillAPromise() {
        // The "attached to" guard must not swallow the file sense.
        XCTAssertNotNil(promised("The invoice is attached to this email."))
        XCTAssertNotNil(promised("The scan is attached to the message."))
    }

    func test_urlsAndAddressesAreNotPromises() {
        XCTAssertNil(promised("Grab it at https://example.com/attachment/9931 when you can."))
        XCTAssertNil(promised("Write to attachments@example.com if it bounces."))
    }

    func test_reportsTheMatchedPhrase() {
        XCTAssertEqual(promised("Please find attached the signed copy.")?.lowercased(),
                       "please find attached")
        XCTAssertEqual(promised("Here's the spreadsheet.")?.lowercased(), "here's the spreadsheet")
    }

    // MARK: - authored text (quotes + furniture are not the user's words)

    private let furniture = """


    Matt Blum
    matt@mattblum.com

    On Jul 14, 2026 at 9:26 AM, Chrisanne wrote:
    """

    /// A reply whose quoted original says "see attached", built the way
    /// `AppState.quotedHeader` builds one: the quote carries `.pmBlock`.
    private func replyQuoting(_ quoted: String, typed: String) -> NSAttributedString {
        let result = NSMutableAttributedString(string: typed + "\n" + furniture + "\n")
        result.append(NSAttributedString(string: quoted,
                                         attributes: [.pmBlock: BlockStyle.quote.rawValue]))
        return result
    }

    func test_quotedOriginalIsNotTheUsersPromise() {
        let body = replyQuoting("Please find attached the agenda.", typed: "Thanks, will read.")
        let authored = AttachmentIntent.authoredText(in: body, furniture: furniture)
        XCTAssertNil(AttachmentIntent.promisedFile(in: authored))
    }

    func test_typedPromiseAboveAQuoteStillFires() {
        let body = replyQuoting("What did you think?", typed: "Here's the spreadsheet.")
        let authored = AttachmentIntent.authoredText(in: body, furniture: furniture)
        XCTAssertNotNil(AttachmentIntent.promisedFile(in: authored))
    }

    func test_quoteIsStrippedEvenWithoutFurnitureBaseline() {
        // A draft resumed from disk has no furniture — the .pmBlock quote
        // attribute has to carry the whole job on its own.
        let body = replyQuoting("I've attached the report.", typed: "Got it.")
        let authored = AttachmentIntent.authoredText(in: body, furniture: nil)
        XCTAssertNil(AttachmentIntent.promisedFile(in: authored))
    }

    func test_signatureLinesAreNotAuthored() {
        let signature = "\n\nMatt Blum\nSee attached disclosures at example.com"
        let body = NSAttributedString(string: "Quick note." + signature)
        let authored = AttachmentIntent.authoredText(in: body, furniture: signature)
        XCTAssertNil(AttachmentIntent.promisedFile(in: authored))
    }

    // MARK: - the draft predicate

    private let file = ComposeAttachment(filename: "a.pdf", mimeType: "application/pdf", data: Data([1]))

    private func draft(_ text: String) -> ComposeDraft {
        ComposeDraft(body: NSAttributedString(string: text))
    }

    func test_promiseWithNoFileRaisesTheReminder() {
        XCTAssertEqual(draft("I've attached the invoice.").missingAttachmentPhrase?.lowercased(),
                       "attached")
    }

    func test_noPromiseNoReminder() {
        XCTAssertNil(draft("Lunch on Thursday?").missingAttachmentPhrase)
    }

    func test_attachingAFileClearsTheReminder() {
        let d = draft("I've attached the invoice.")
        XCTAssertNotNil(d.missingAttachmentPhrase)
        d.attachments.append(file)
        XCTAssertNil(d.missingAttachmentPhrase)
    }

    func test_removingTheFileBringsTheReminderBack() {
        let d = draft("See attached.")
        d.attachments.append(file)
        XCTAssertNil(d.missingAttachmentPhrase)
        d.attachments.removeAll()
        XCTAssertNotNil(d.missingAttachmentPhrase)
    }

    func test_subjectAloneCanPromise() {
        let d = draft("")
        d.subject = "Invoice attached"
        XCTAssertNotNil(d.missingAttachmentPhrase)
    }

    func test_inlineImageCountsAsAttached() {
        let d = draft("Here's the screenshot.")
        XCTAssertNotNil(d.missingAttachmentPhrase)
        let image = NSMutableAttributedString(attributedString: d.body)
        image.append(NSAttributedString(string: "\u{FFFC}", attributes: [
            .pmInlineImage: PMInlineImage(cid: "c@vireo", mimeType: "image/png",
                                          data: Data([1]), displayWidth: 10),
        ]))
        d.body = image
        XCTAssertNil(d.missingAttachmentPhrase)
    }

    func test_acknowledgementResetsWhenThePromiseIsKeptAgain() {
        // "Send Anyway" sticks for the draft — but attaching a file and breaking
        // a NEW promise must warn again rather than silently ride the old pass.
        let d = draft("See attached.")
        d.attachmentWarningAcknowledged = true
        d.attachments.append(file)          // promise kept → acknowledgement stale
        XCTAssertFalse(d.attachmentWarningAcknowledged)
        d.attachments.removeAll()
        XCTAssertNotNil(d.missingAttachmentPhrase)
    }
}

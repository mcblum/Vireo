import XCTest
@testable import Vireo

/// The blank-send confirmation (Matt's ask, .45): sending a message that adds
/// no text and no new attachments of the user's own — just the prefilled
/// quoted history, signature, blank lines — should prompt first. The predicate
/// compares the body against the prefill "furniture" captured at draft
/// creation, as a word-subsequence so a trimmed-down quote still reads blank.
final class BlankSendTests: XCTestCase {

    private let furniture = """


    Matt Blum
    matt@mattblum.com

    On Jul 14, 2026 at 9:26 AM, Chrisanne wrote:
    Thank you for the effort here, Matt. Louis is at a camp this week.
    """

    private func replyDraft(bodyExtra: String = "", body: String? = nil) -> ComposeDraft {
        let draft = ComposeDraft(body: NSAttributedString(string: (body ?? furniture) + bodyExtra))
        draft.prefillFurniturePlain = furniture
        return draft
    }

    // MARK: - body text

    func test_untouchedReplyPrefillIsBlank() {
        XCTAssertTrue(replyDraft().isBlankSend)
    }

    func test_whitespaceAndBlankLinesStayBlank() {
        XCTAssertTrue(replyDraft(bodyExtra: "\n\n   \n\t\n ").isBlankSend)
        XCTAssertTrue(ComposeDraft(body: NSAttributedString(string: "  \n\n \t ")).isBlankSend)
    }

    func test_typedTextIsNotBlank() {
        XCTAssertFalse(replyDraft(bodyExtra: "\nSounds good!").isBlankSend)
    }

    func test_typedTextAtTopIsNotBlank() {
        let draft = replyDraft(body: "Works for us." + furniture)
        XCTAssertFalse(draft.isBlankSend)
    }

    func test_trimmedQuoteWithNothingTypedIsStillBlank() {
        // User deleted the signature and half the quote, typed nothing.
        let draft = replyDraft(body: "On Jul 14, 2026 at 9:26 AM, Chrisanne wrote:\nThank you for the effort")
        XCTAssertTrue(draft.isBlankSend)
    }

    func test_editedQuoteWordIsNotBlank() {
        let draft = replyDraft(body: furniture.replacingOccurrences(of: "camp", with: "cabin"))
        XCTAssertFalse(draft.isBlankSend)
    }

    func test_emptyBodyIsBlankEvenWithoutBaseline() {
        XCTAssertTrue(ComposeDraft(body: NSAttributedString(string: "")).isBlankSend)
    }

    func test_resumedDraftWithTextIsNeverBlank() {
        // No baseline (resumed from disk) → only a truly empty body is blank.
        let draft = ComposeDraft(body: NSAttributedString(string: "Real content from an old session."))
        XCTAssertNil(draft.prefillFurniturePlain)
        XCTAssertFalse(draft.isBlankSend)
    }

    func test_inlineImageIsNotBlank() {
        // NSTextAttachment renders as U+FFFC in .string — a pasted image is content.
        let draft = replyDraft(bodyExtra: "\n\u{FFFC}")
        XCTAssertFalse(draft.isBlankSend)
    }

    // MARK: - attachments

    private let file = ComposeAttachment(filename: "a.pdf", mimeType: "application/pdf", data: Data([1]))

    func test_userAttachmentRescuesTextlessSend() {
        let draft = replyDraft()
        draft.attachments.append(file)
        XCTAssertFalse(draft.isBlankSend)
    }

    func test_forwardStagedAttachmentDoesNotRescue() {
        let draft = replyDraft()
        draft.prefillAttachmentIDs.insert(file.id)
        draft.attachments.append(file)
        XCTAssertTrue(draft.isBlankSend)
    }

    // MARK: - exemptions

    func test_unsubscribeDraftAllowsBlank() {
        let draft = ComposeDraft(body: NSAttributedString(string: ""))
        draft.allowsBlankSend = true
        XCTAssertFalse(draft.isBlankSend)
    }

    func test_mailtoPrefillBodyIsNotBlank() {
        // mailto body text is caller content; furniture excludes it.
        let draft = ComposeDraft(body: NSAttributedString(string: "Check out this page\n\nMatt Blum"))
        draft.prefillFurniturePlain = "\n\nMatt Blum"
        XCTAssertFalse(draft.isBlankSend)
    }

    // MARK: - helpers

    func test_wordSubsequence() {
        XCTAssertTrue(ComposeDraft.isWordSubsequence([], of: []))
        XCTAssertTrue(ComposeDraft.isWordSubsequence(["a", "c"], of: ["a", "b", "c"]))
        XCTAssertFalse(ComposeDraft.isWordSubsequence(["c", "a"], of: ["a", "b", "c"]))
        XCTAssertFalse(ComposeDraft.isWordSubsequence(["a", "a"], of: ["a", "b", "c"]))
        XCTAssertFalse(ComposeDraft.isWordSubsequence(["x"], of: ["a", "b", "c"]))
    }
}

import XCTest
@testable import Vireo

/// The reader's Delete-key decisioning (ReaderView.deleteKeyAction): with a
/// message singled out in the conversation, Delete discards a draft (behind
/// the confirmation) or trashes anything else, message-scoped — and it must
/// NEVER fire while typing (search field / compose editor) or with the
/// composer up, and never without a singled-out message (the event then falls
/// through untouched to the message list's own Delete handling).
final class ReaderDeleteActionTests: XCTestCase {

    private func message(tags: [String]) -> ParsedMessage {
        ParsedMessage(id: "m@x",
                      from: EmailAddress(name: nil, address: "matt@example.com"),
                      to: [EmailAddress(name: nil, address: "kess@example.com")],
                      cc: [],
                      subject: "s",
                      date: Date(timeIntervalSince1970: 1_700_000_000),
                      tags: tags,
                      body: "b",
                      isHTML: false)
    }

    func testDraftSelectionAsksToDiscard() {
        XCTAssertEqual(ReaderView.deleteKeyAction(selected: message(tags: ["draft"]),
                                                  typingActive: false, composeOpen: false),
                       .confirmDiscardDraft)
    }

    func testNonDraftSelectionTrashesTheMessage() {
        XCTAssertEqual(ReaderView.deleteKeyAction(selected: message(tags: ["inbox"]),
                                                  typingActive: false, composeOpen: false),
                       .trashMessage)
    }

    func testNoSelectionFallsThroughToTheList() {
        XCTAssertEqual(ReaderView.deleteKeyAction(selected: nil,
                                                  typingActive: false, composeOpen: false),
                       .none)
    }

    func testTypingNeverCaptures() {
        // The HANDOFF invariant: no stray captures from the search field (or
        // any text input) — Backspace must keep deleting characters.
        XCTAssertEqual(ReaderView.deleteKeyAction(selected: message(tags: ["draft"]),
                                                  typingActive: true, composeOpen: false),
                       .none)
        XCTAssertEqual(ReaderView.deleteKeyAction(selected: message(tags: ["inbox"]),
                                                  typingActive: true, composeOpen: false),
                       .none)
    }

    func testOpenComposerNeverCaptures() {
        XCTAssertEqual(ReaderView.deleteKeyAction(selected: message(tags: ["inbox"]),
                                                  typingActive: false, composeOpen: true),
                       .none)
    }
}

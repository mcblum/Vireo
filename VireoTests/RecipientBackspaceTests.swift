import XCTest
@testable import Vireo

/// The recipient field's empty-input backspace: first press arms the last
/// chip, second press deletes it (field report 2026-07-29 — the onKeyPress
/// path had stopped receiving the event; the state machine now also drives an
/// AppKit event monitor).
final class RecipientBackspaceTests: XCTestCase {

    func testTypingTextLeavesBackspaceToTheFieldEditor() {
        XCTAssertEqual(RecipientBackspace.action(inputEmpty: false, selectedPill: nil, pillCount: 3),
                       .none)
        // Even with a pill armed, text in the field means backspace edits text.
        XCTAssertEqual(RecipientBackspace.action(inputEmpty: false, selectedPill: 2, pillCount: 3),
                       .none)
    }

    func testFirstPressArmsTheLastChip() {
        XCTAssertEqual(RecipientBackspace.action(inputEmpty: true, selectedPill: nil, pillCount: 3),
                       .select(2))
    }

    func testSecondPressDeletesTheArmedChip() {
        XCTAssertEqual(RecipientBackspace.action(inputEmpty: true, selectedPill: 2, pillCount: 3),
                       .delete(2))
    }

    func testArmedClickSelectedChipDeletesThatOneNotTheLast() {
        // The user can click any pill to arm it — backspace then removes THAT.
        XCTAssertEqual(RecipientBackspace.action(inputEmpty: true, selectedPill: 0, pillCount: 3),
                       .delete(0))
    }

    func testEmptyFieldWithNoChipsIgnores() {
        XCTAssertEqual(RecipientBackspace.action(inputEmpty: true, selectedPill: nil, pillCount: 0),
                       .none)
    }

    func testStaleSelectionBeyondCountReArmsInsteadOfCrashing() {
        // A pill removed by its × while another was armed can leave a stale
        // index; the machine must recover, not delete out of bounds.
        XCTAssertEqual(RecipientBackspace.action(inputEmpty: true, selectedPill: 5, pillCount: 3),
                       .select(2))
    }
}

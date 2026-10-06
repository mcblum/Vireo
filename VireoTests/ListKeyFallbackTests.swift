import XCTest
@testable import Vireo

/// Pins the guard set of the window-level triage-key fallback — the monitor that
/// makes R/E/#/… work when the reader (not the message list) holds focus.
/// See ListKeyFallback in ThreadTableCells.swift.
final class ListKeyFallbackTests: XCTestCase {

    private func decide(_ chars: String,
                        modifiers: NSEvent.ModifierFlags = [],
                        tableFocused: Bool = false,
                        typingActive: Bool = false,
                        composeOpen: Bool = false) -> ListKeyFallback.Decision {
        ListKeyFallback.decision(chars: chars,
                                 modifiers: modifiers,
                                 tableFocused: tableFocused,
                                 typingActive: typingActive,
                                 composeOpen: composeOpen)
    }

    // The reported bug: focus in the reader, R must reach reply — not beep.
    func test_replyKeyTriagesWhenTableUnfocused() {
        XCTAssertEqual(decide("r"), .triage("r"))
    }

    func test_everyTriageCharRoutes() {
        for ch: Character in ["e", "#", "s", "u", "r", "a", "f", "!"] {
            XCTAssertEqual(decide(String(ch)), .triage(ch), "\(ch) should triage")
        }
    }

    // ⇧R (or caps lock) must still reply — chars are lowercased in the decision.
    func test_shiftedLetterIsLowercased() {
        XCTAssertEqual(decide("R", modifiers: [.shift]), .triage("r"))
    }

    // "!" arrives as a shifted key — shift alone must not disqualify it.
    func test_bangSurvivesShiftModifier() {
        XCTAssertEqual(decide("!", modifiers: [.shift]), .triage("!"))
    }

    func test_vimKeysMoveSelection() {
        XCTAssertEqual(decide("j"), .move(1))
        XCTAssertEqual(decide("k"), .move(-1))
    }

    // The focused table's own keyDown owns the key (multi-select semantics,
    // ⇧-click anchor) — the fallback must stand down entirely.
    func test_passesWhenTableFocused() {
        XCTAssertEqual(decide("r", tableFocused: true), .pass)
        XCTAssertEqual(decide("j", tableFocused: true), .pass)
    }

    // Typing contexts keep their letters: search field, composer, any field editor.
    func test_passesWhileTyping() {
        XCTAssertEqual(decide("r", typingActive: true), .pass)
    }

    func test_passesWhileComposeOpen() {
        XCTAssertEqual(decide("e", composeOpen: true), .pass)
    }

    // ⌘R is the menu-bar reply, ⌃/⌥ chords belong to the system — never intercept.
    func test_passesWithCommandOptionControl() {
        XCTAssertEqual(decide("r", modifiers: [.command]), .pass)
        XCTAssertEqual(decide("r", modifiers: [.option]), .pass)
        XCTAssertEqual(decide("r", modifiers: [.control]), .pass)
    }

    // Non-triage keys (letters, space, arrows' function chars) pass untouched.
    func test_passesForUnrelatedKeys() {
        XCTAssertEqual(decide("x"), .pass)
        XCTAssertEqual(decide(" "), .pass)
        XCTAssertEqual(decide("\u{F701}"), .pass)   // ↓ arrow's character
        XCTAssertEqual(decide(""), .pass)
    }
}

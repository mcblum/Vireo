import XCTest
@testable import Vireo

/// The slash menu's trigger boundary (design review, 0.0.76: "protect
/// ordinary typing — trigger at a new block or another deliberate boundary
/// so URLs and paths don't summon it"). Pure string logic: `textBefore` is
/// everything already typed on the current line, before the "/".
final class SlashTriggerTests: XCTestCase {

    func test_opensAtTheVeryStartOfALine() {
        XCTAssertTrue(SlashTrigger.shouldOpen(textBefore: ""))
    }

    func test_opensAfterOnlyWhitespaceOnTheLine() {
        XCTAssertTrue(SlashTrigger.shouldOpen(textBefore: "   "))
        XCTAssertTrue(SlashTrigger.shouldOpen(textBefore: "\t"))
    }

    func test_doesNotOpenMidSentenceAfterASingleSpace() {
        // The old rule ("preceded by one space") would have opened here —
        // this is the regression the block-boundary tightening fixes.
        XCTAssertFalse(SlashTrigger.shouldOpen(textBefore: "see notes "))
    }

    func test_doesNotOpenInsideAFilePath() {
        XCTAssertFalse(SlashTrigger.shouldOpen(textBefore: "cd "))
    }

    func test_doesNotOpenMidWord() {
        XCTAssertFalse(SlashTrigger.shouldOpen(textBefore: "foo"))
    }

    func test_doesNotOpenAfterAColon_urlShape() {
        // "https:/" — the character right before this "/" is the FIRST slash
        // of "//", which the caller's word-char walk already rejects before
        // ever calling shouldOpen; this asserts the boundary rule itself
        // would also reject a bare "https:" prefix.
        XCTAssertFalse(SlashTrigger.shouldOpen(textBefore: "https:"))
    }
}

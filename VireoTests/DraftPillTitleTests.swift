import XCTest
@testable import Vireo

/// A minimized draft's pill text. Truncation lives in the string rather than in
/// layout so every pill hugs its own content — the only way a stack's even
/// spacing reads as even gaps between capsules (owner, 2026-09-20).
final class DraftPillTitleTests: XCTestCase {

    func testAnEmptySubjectIsNamed() {
        XCTAssertEqual(DraftPillTitle.text(for: ""), DraftPillTitle.untitled)
        XCTAssertEqual(DraftPillTitle.text(for: "   \n "), DraftPillTitle.untitled,
                       "whitespace is not a subject")
    }

    func testAShortSubjectIsUntouched() {
        XCTAssertEqual(DraftPillTitle.text(for: "Proposed changes to MPS"),
                       "Proposed changes to MPS")
    }

    func testASubjectExactlyAtTheLimitIsUntouched() {
        let exact = String(repeating: "a", count: DraftPillTitle.limit)
        XCTAssertEqual(DraftPillTitle.text(for: exact), exact, "no ellipsis for something that fits")
    }

    func testALongSubjectIsCutAndMarked() {
        let text = DraftPillTitle.text(for: "Bryn Mawr Neighborhood Meeting about the new crossing")
        XCTAssertTrue(text.hasSuffix("\u{2026}"), "a cut subject must say it was cut: \(text)")
        XCTAssertLessThanOrEqual(text.count, DraftPillTitle.limit + 1)
    }

    func testAWholeWordEndingAtTheLimitIsKept() {
        // "Bryn Mawr Neighborhood Meeting" is exactly the limit, so the cut is
        // already clean and the word-boundary rule must not shorten it further.
        let text = DraftPillTitle.text(for: "Bryn Mawr Neighborhood Meeting about the new crossing")
        XCTAssertEqual(text, "Bryn Mawr Neighborhood Meeting\u{2026}")
    }

    func testAMidWordCutBacksUpToTheWordBoundary() {
        // First 30 characters land inside "meeting"; backing up beats stranding
        // a stub the reader has to decode.
        let text = DraftPillTitle.text(for: "Neighborhood association meeting notes")
        XCTAssertEqual(text, "Neighborhood association\u{2026}")
        XCTAssertFalse(text.contains(" \u{2026}"), "no space stranded before the ellipsis")
    }

    func testAnUnbrokenRunIsCutMidWordRatherThanVanishing() {
        // One long token has no boundary to prefer; cutting it is still better
        // than returning an ellipsis on its own.
        let text = DraftPillTitle.text(for: String(repeating: "x", count: 80))
        XCTAssertEqual(text.count, DraftPillTitle.limit + 1)
        XCTAssertTrue(text.hasPrefix("xxxx"))
    }

    func testSurroundingWhitespaceIsTrimmed() {
        XCTAssertEqual(DraftPillTitle.text(for: "  Lunch?  "), "Lunch?")
    }
}

import XCTest
@testable import Vireo

/// The snippet store's load-time self-heal (0.0.62): before it, the note()
/// backfill stored HTML bodies raw and write-once made the damage permanent —
/// a fresh draft's preview line read "<!DOCTYPE html><html><body>…" (owner
/// screenshot 2026-08-07). The heal drops recognizable raw-markup entries so
/// the tag-stripping fetch path rebuilds them; everything else survives.
final class SnippetStoreHealTests: XCTestCase {

    func testDropsWholeDocumentMarkup() {
        let stored = [
            "a": "<!DOCTYPE html><html><body><br><div>On Aug 6, 2026, Breck Admissions wrote:</div>",
            "b": "<HTML><BODY>upper-case senders exist too",
            "c": "text before <blockquote style=\"margin:0\">a quote</blockquote>",
        ]
        XCTAssertTrue(SnippetStore.healed(stored).isEmpty)
    }

    func testKeepsHonestPlainText() {
        let stored = [
            "love": "<3 you too — see you at 6",
            "math": "x < y holds whenever y > x, obviously",
            "normal": "Scott Wade from Breck Admissions informs Matt and Katy that…",
        ]
        XCTAssertEqual(SnippetStore.healed(stored), stored)
    }
}

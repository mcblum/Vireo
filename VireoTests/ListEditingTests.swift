import XCTest
@testable import Vireo

/// The composer's list model: literal markers ("•\t", "3.\t") + a per-paragraph
/// level attribute, kept consistent by ListRenumberer and serialized as nested
/// <ul>/<ol>. These tests drive the pure logic on attributed strings directly.
final class ListEditingTests: XCTestCase {

    // MARK: Builders

    /// Build a document from (text, block, level) paragraphs. Text should include
    /// its literal marker for list items.
    private func doc(_ paragraphs: [(text: String, block: BlockStyle, level: Int)]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (i, p) in paragraphs.enumerated() {
            let line = p.text + (i == paragraphs.count - 1 ? "" : "\n")
            var attrs: [NSAttributedString.Key: Any] = [
                .pmBlock: p.block.rawValue,
                .paragraphStyle: p.block.paragraphStyle(level: p.level),
                .font: EditorFont.body,
            ]
            if p.block == .bulletList || p.block == .numberedList { attrs[.pmListLevel] = p.level }
            out.append(NSAttributedString(string: line, attributes: attrs))
        }
        return out
    }

    private func applied(_ attr: NSAttributedString, _ edits: [ListRenumberer.Edit]) -> String {
        let m = NSMutableAttributedString(attributedString: attr)
        for e in edits.reversed() { m.replaceCharacters(in: e.range, with: e.replacement) }
        return m.string
    }

    // MARK: ListMarker

    func testParsesNumberedMarker() {
        let m = ListMarker.parse("12.\tItem")
        XCTAssertEqual(m?.length, 4)
        XCTAssertEqual(m?.isNumbered, true)
        XCTAssertEqual(m?.number, 12)
    }

    func testParsesEveryBulletGlyph() {
        for glyph in ["•", "◦", "▪"] {
            XCTAssertNotNil(ListMarker.parse("\(glyph)\tItem"), "glyph \(glyph)")
        }
    }

    func testRejectsPlainText() {
        XCTAssertNil(ListMarker.parse("Just a sentence."))
        XCTAssertNil(ListMarker.parse("1. no tab after"))
    }

    // MARK: Renumbering

    func testInsertedItemRenumbersTheRest() {
        // 1, then an inserted "2", then stale "2", "3" → must become 1,2,3,4.
        let d = doc([
            ("1.\ta", .numberedList, 0),
            ("2.\tinserted", .numberedList, 0),
            ("2.\tb", .numberedList, 0),
            ("3.\tc", .numberedList, 0),
        ])
        let result = applied(d, ListRenumberer.edits(in: d, around: 0))
        XCTAssertEqual(result, "1.\ta\n2.\tinserted\n3.\tb\n4.\tc")
    }

    func testDeletedItemClosesTheGap() {
        let d = doc([
            ("1.\ta", .numberedList, 0),
            ("3.\tc", .numberedList, 0),
            ("4.\td", .numberedList, 0),
        ])
        let result = applied(d, ListRenumberer.edits(in: d, around: 3))
        XCTAssertEqual(result, "1.\ta\n2.\tc\n3.\td")
    }

    func testSubListRestartsAndParentResumes() {
        let d = doc([
            ("1.\ta", .numberedList, 0),
            ("9.\tsub1", .numberedList, 1),
            ("9.\tsub2", .numberedList, 1),
            ("9.\tb", .numberedList, 0),
        ])
        let result = applied(d, ListRenumberer.edits(in: d, around: 0))
        XCTAssertEqual(result, "1.\ta\n1.\tsub1\n2.\tsub2\n2.\tb")
    }

    func testSecondSubListRestartsAtOne() {
        let d = doc([
            ("1.\ta", .numberedList, 0),
            ("1.\ta-sub", .numberedList, 1),
            ("2.\tb", .numberedList, 0),
            ("5.\tb-sub", .numberedList, 1),
        ])
        let result = applied(d, ListRenumberer.edits(in: d, around: 0))
        XCTAssertEqual(result, "1.\ta\n1.\ta-sub\n2.\tb\n1.\tb-sub")
    }

    func testBulletGlyphFollowsLevel() {
        let d = doc([
            ("•\ta", .bulletList, 0),
            ("•\tsub", .bulletList, 1),   // wrong glyph for level 1
        ])
        let result = applied(d, ListRenumberer.edits(in: d, around: 0))
        XCTAssertEqual(result, "•\ta\n◦\tsub")
    }

    func testKindChangeAtSameLevelRestartsCount() {
        let d = doc([
            ("1.\ta", .numberedList, 0),
            ("2.\tb", .numberedList, 0),
            ("•\tbullet", .bulletList, 0),
            ("7.\tc", .numberedList, 0),
        ])
        let result = applied(d, ListRenumberer.edits(in: d, around: 0))
        XCTAssertEqual(result, "1.\ta\n2.\tb\n•\tbullet\n1.\tc")
    }

    func testHealsDestroyedMarker() {
        // A selection-delete ate the marker but the paragraph is still a list item.
        let d = doc([
            ("1.\ta", .numberedList, 0),
            ("orphan", .numberedList, 0),
        ])
        let result = applied(d, ListRenumberer.edits(in: d, around: 0))
        XCTAssertEqual(result, "1.\ta\n2.\torphan")
    }

    func testRunBoundedByBodyParagraphs() {
        let d = doc([
            ("intro", .body, 0),
            ("5.\ta", .numberedList, 0),
            ("5.\tb", .numberedList, 0),
            ("outro", .body, 0),
        ])
        let result = applied(d, ListRenumberer.edits(in: d, around: 7))
        XCTAssertEqual(result, "intro\n1.\ta\n2.\tb\noutro")
    }

    func testNoEditsOutsideLists() {
        let d = doc([("hello", .body, 0), ("world", .body, 0)])
        XCTAssertTrue(ListRenumberer.edits(in: d, around: 2).isEmpty)
    }

    func testAnchorOnBodyLineAfterRunStillRenumbers() {
        let d = doc([
            ("2.\ta", .numberedList, 0),
            ("after", .body, 0),
        ])
        // Anchor inside "after" — the run above still gets fixed.
        let result = applied(d, ListRenumberer.edits(in: d, around: 6))
        XCTAssertEqual(result, "1.\ta\nafter")
    }

    // MARK: Serialization

    func testSerializesNestedLists() {
        let d = doc([
            ("1.\ta", .numberedList, 0),
            ("1.\tsub", .numberedList, 1),
            ("2.\tb", .numberedList, 0),
        ])
        XCTAssertEqual(RichTextSerializer.html(from: d),
                       "<ol><li>a<ol><li>sub</li></ol></li><li>b</li></ol>")
    }

    func testSerializesMixedNesting() {
        let d = doc([
            ("•\ta", .bulletList, 0),
            ("1.\tsub", .numberedList, 1),
            ("•\tb", .bulletList, 0),
        ])
        XCTAssertEqual(RichTextSerializer.html(from: d),
                       "<ul><li>a<ol><li>sub</li></ol></li><li>b</li></ul>")
    }

    func testSerializerClampsSkippedLevels() {
        // A level-2 item with no level-1 parent must still nest validly.
        let d = doc([
            ("1.\ta", .numberedList, 0),
            ("1.\tdeep", .numberedList, 2),
        ])
        XCTAssertEqual(RichTextSerializer.html(from: d),
                       "<ol><li>a<ol><li>deep</li></ol></li></ol>")
    }

    func testListFollowedByBodyClosesAllLevels() {
        let d = doc([
            ("1.\ta", .numberedList, 0),
            ("1.\tsub", .numberedList, 1),
            ("done", .body, 0),
        ])
        XCTAssertEqual(RichTextSerializer.html(from: d),
                       "<ol><li>a<ol><li>sub</li></ol></li></ol><div>done</div>")
    }

    func testPlainTextIndentsNestedItems() {
        let d = doc([
            ("1.\ta", .numberedList, 0),
            ("1.\tsub", .numberedList, 1),
            ("done", .body, 0),
        ])
        XCTAssertEqual(RichTextSerializer.plain(from: d), "1. a\n  1. sub\ndone")
    }
}

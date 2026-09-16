import XCTest
@testable import Vireo

/// The slash menu's template-row preview (design review, 0.0.76: "preview
/// longer templates... show the first ~3 lines in the subtitle slot").
final class TemplatePreviewTests: XCTestCase {

    func test_emptyBody_yieldsEmptyPreview() {
        XCTAssertEqual(TemplatePreview.preview(of: ""), "")
    }

    func test_singleShortLine_passesThroughUnchanged() {
        XCTAssertEqual(TemplatePreview.preview(of: "Thanks for reaching out!"), "Thanks for reaching out!")
    }

    func test_joinsUpToThreeLines() {
        let body = "Hi {{to.first}},\nThanks for reaching out.\nLet's talk soon.\nA fourth line that's excluded."
        XCTAssertEqual(TemplatePreview.preview(of: body),
                       "Hi {{to.first}}, · Thanks for reaching out. · Let's talk soon.")
    }

    func test_blankLinesAreSkipped_notCountedTowardTheThreeLineLimit() {
        let body = "First line\n\n\nSecond line\nThird line"
        XCTAssertEqual(TemplatePreview.preview(of: body), "First line · Second line · Third line")
    }

    func test_softLineBreaksAreTreatedAsLineBoundaries() {
        // Shift+Return serializes as U+2028 inside one paragraph — the
        // preview should still treat it as a line break.
        let body = "One\u{2028}Two\u{2028}Three"
        XCTAssertEqual(TemplatePreview.preview(of: body), "One · Two · Three")
    }

    func test_longJoinedResult_truncatesWithEllipsis() {
        let longLine = String(repeating: "x", count: 200)
        let result = TemplatePreview.preview(of: longLine, maxLength: 20)
        XCTAssertEqual(result.count, 21, "20 chars + the ellipsis")
        XCTAssertTrue(result.hasSuffix("…"))
    }

    func test_maxLinesIsConfigurable() {
        let body = "One\nTwo\nThree\nFour"
        XCTAssertEqual(TemplatePreview.preview(of: body, maxLines: 2), "One · Two")
    }
}

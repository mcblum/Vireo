import XCTest
@testable import Vireo

/// The Text Size setting's pure mappings: raw-string persistence, the scale
/// factors, point rounding, the reader's CSS pixel size, and the list row
/// heights that must scale in step with the type (or Large clips).
final class TextSizeTests: XCTestCase {

    // MARK: Persistence round-trip

    func testRawValuesAreStable() {
        // These strings live in UserDefaults — changing them silently resets
        // every user to Default.
        XCTAssertEqual(TextSize.small.rawValue, "small")
        XCTAssertEqual(TextSize.standard.rawValue, "default")
        XCTAssertEqual(TextSize.large.rawValue, "large")
        XCTAssertEqual(TextSize.storageKey, "textSize")
    }

    func testFromRawToleratesUnknownStrings() {
        XCTAssertEqual(TextSize.from("small"), .small)
        XCTAssertEqual(TextSize.from("default"), .standard)
        XCTAssertEqual(TextSize.from("large"), .large)
        XCTAssertEqual(TextSize.from(""), .standard)
        XCTAssertEqual(TextSize.from("huge"), .standard)   // legacy/garbage → Default
    }

    // MARK: Scale mapping

    func testScaledBodySizes() {
        // Base 14 (list body/subject) → 12 / 14 / 16, whole points.
        XCTAssertEqual(TextSize.small.scaled(14), 12)
        XCTAssertEqual(TextSize.standard.scaled(14), 14)
        XCTAssertEqual(TextSize.large.scaled(14), 16)
    }

    func testScaledSecondarySizes() {
        // Summary base 12 → 10 / 12 / 14; caption base 10 → 9 / 10 / 12.
        XCTAssertEqual(TextSize.small.scaled(12), 10)
        XCTAssertEqual(TextSize.large.scaled(12), 14)
        XCTAssertEqual(TextSize.small.scaled(10), 9)
        XCTAssertEqual(TextSize.large.scaled(10), 12)
    }

    func testStandardIsIdentity() {
        for base: CGFloat in [10, 11, 12, 14, 15] {
            XCTAssertEqual(TextSize.standard.scaled(base), base)
        }
    }

    // MARK: Reader CSS

    func testReaderBodyPixelSizes() {
        XCTAssertEqual(TextSize.small.readerBodyPx, 13)
        XCTAssertEqual(TextSize.standard.readerBodyPx, 15)
        XCTAssertEqual(TextSize.large.readerBodyPx, 17)
    }

    func testCSSVariablesCarryBodySize() {
        let light = Theme.cssVariables(for: .light, textSize: .large)
        XCTAssertEqual(light["--body-size"], "17px")
        let dark = Theme.cssVariables(for: .dark, textSize: .small)
        XCTAssertEqual(dark["--body-size"], "13px")
        // Default parameter keeps un-migrated call sites at the base size.
        XCTAssertEqual(Theme.cssVariables(for: .light)["--body-size"], "15px")
    }

    // MARK: Row heights scale with the type

    func testListRowHeightsScale() {
        // 0.0.85: 4pt row padding (was 7) — 86/56 → 80/50 at Standard.
        XCTAssertEqual(Theme.listRowHeight(withSummary: false, textSize: .standard), 50)
        XCTAssertEqual(Theme.listRowHeight(withSummary: true, textSize: .standard), 80)
        XCTAssertEqual(Theme.listRowHeight(withSummary: false, textSize: .small), 43)
        XCTAssertEqual(Theme.listRowHeight(withSummary: false, textSize: .large), 57)
        XCTAssertEqual(Theme.listRowHeight(withSummary: true, textSize: .small), 68)
        XCTAssertEqual(Theme.listRowHeight(withSummary: true, textSize: .large), 92)
    }

    /// The summary row height must COVER its content plus the row padding — the
    /// two are set independently in Theme, and shrinking the padding (or growing
    /// the type) without revisiting the height silently clips the second summary
    /// line, with no runtime warning: the text just disappears mid-word.
    func testSummaryRowHeightCoversItsContentPlusPadding() {
        // 18 (15pt sender) + 3 + 17 (14pt subject) + 3 + 2×15 (12pt summary lines).
        let content: CGFloat = 18 + 3 + 17 + 3 + 30
        XCTAssertGreaterThanOrEqual(Theme.listRowHeight(withSummary: true, textSize: .standard),
                                    content + 2 * Theme.listRowVerticalPadding)
    }

    /// The row margins form a deliberate hierarchy, NOT an even box: top/bottom
    /// are the most compact (rows separate by the sender's size + contrast, not
    /// whitespace), trailing is roomier, and leading is widest because it carries
    /// the unread-dot gutter.
    /// The tightened rhythm (0.0.85) trims only the OUTER padding: the row is
    /// exactly its content box plus the padding, and the padding is the gap
    /// between conversations — no more than 4pt each side.
    func testRowHeightIsContentPlusOuterPadding() {
        XCTAssertEqual(Theme.listRowHeight(withSummary: true, textSize: .standard),
                       Theme.listRowSummaryContentHeight + 2 * Theme.listRowVerticalPadding)
        XCTAssertEqual(Theme.listRowHeight(withSummary: false, textSize: .standard),
                       Theme.listRowPlainContentHeight + 2 * Theme.listRowVerticalPadding)
        XCTAssertLessThanOrEqual(Theme.listRowVerticalPadding, 4)
    }

    /// An expanded child row shares the parent's fixed height and padding: its
    /// sender + optional 11pt subject + two summary lines must fit too.
    func testChildRowWithSubjectFitsTheRow() {
        // 18 (15pt sender) + 3 + 14 (11pt subject) + 3 + 2×15 (summary lines).
        let content: CGFloat = 18 + 3 + 14 + 3 + 30
        XCTAssertGreaterThanOrEqual(Theme.listRowHeight(withSummary: true, textSize: .standard),
                                    content + 2 * Theme.listRowVerticalPadding)
    }

    func testRowMarginHierarchy() {
        XCTAssertLessThan(Theme.listRowVerticalPadding, Theme.listRowTrailingInset,
                          "top/bottom are the most compact margin")
        XCTAssertLessThan(Theme.listRowTrailingInset, Theme.listRowLeadingInset,
                          "leading is widest — it holds the dot gutter")
    }

    func testRowHeightGrowsAtLeastAsFastAsType() {
        // Two text lines + AI summary must never outgrow the fixed row height:
        // the height uses the same factor as the fonts, so the padding ratio is
        // preserved at every size.
        for withSummary in [false, true] {
            let base = Theme.listRowHeight(withSummary: withSummary, textSize: .standard)
            for size in TextSize.allCases {
                let h = Theme.listRowHeight(withSummary: withSummary, textSize: size)
                XCTAssertEqual(h, (base * size.factor).rounded())
            }
        }
    }
}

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
        XCTAssertEqual(Theme.listRowHeight(withSummary: false, textSize: .standard), 56)
        XCTAssertEqual(Theme.listRowHeight(withSummary: true, textSize: .standard), 86)
        XCTAssertEqual(Theme.listRowHeight(withSummary: false, textSize: .small), 48)
        XCTAssertEqual(Theme.listRowHeight(withSummary: false, textSize: .large), 64)
        XCTAssertEqual(Theme.listRowHeight(withSummary: true, textSize: .small), 73)
        XCTAssertEqual(Theme.listRowHeight(withSummary: true, textSize: .large), 99)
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

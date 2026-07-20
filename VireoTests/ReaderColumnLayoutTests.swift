import XCTest
@testable import Vireo

/// The reader-column thresholds that fold the action toolbar (icon-only reply
/// buttons + Load Images at the compact stage, then the "…" triage overflow).
/// Pure width → Bool; a wrong answer here means labeled buttons wrapping onto
/// two lines or a truncated Load Images pill just past the pane's minimum
/// (field screenshot, 2026-07-19).
final class ReaderColumnLayoutTests: XCTestCase {

    // MARK: - Compact stage (labels drop to icon-only)

    func testNarrowColumnIsCompact() {
        XCTAssertTrue(ReaderColumnLayout.isCompact(width: 600))
        XCTAssertTrue(ReaderColumnLayout.isCompact(width: ReaderColumnLayout.compactWidth - 1))
    }

    func testThresholdAndWiderIsFullLayout() {
        XCTAssertFalse(ReaderColumnLayout.isCompact(width: ReaderColumnLayout.compactWidth))
        XCTAssertFalse(ReaderColumnLayout.isCompact(width: ReaderColumnLayout.compactWidth + 1))
        XCTAssertFalse(ReaderColumnLayout.isCompact(width: 1400))
    }

    // MARK: - Overflow stage (triage cluster folds into "…")

    func testVeryNarrowColumnOverflows() {
        XCTAssertTrue(ReaderColumnLayout.isOverflow(width: 400))
        XCTAssertTrue(ReaderColumnLayout.isOverflow(width: ReaderColumnLayout.overflowWidth - 1))
    }

    func testOverflowThresholdAndWiderKeepsTheCluster() {
        XCTAssertFalse(ReaderColumnLayout.isOverflow(width: ReaderColumnLayout.overflowWidth))
        XCTAssertFalse(ReaderColumnLayout.isOverflow(width: ReaderColumnLayout.overflowWidth + 1))
    }

    func testUnmeasuredWidthNeverFlashesCompactOrOverflow() {
        // Before the first geometry pass the width reads 0 (or the reader's
        // .infinity seed) — the toolbar must render the full layout, not
        // flash its folded stages on launch.
        XCTAssertFalse(ReaderColumnLayout.isCompact(width: 0))
        XCTAssertFalse(ReaderColumnLayout.isCompact(width: -1))
        XCTAssertFalse(ReaderColumnLayout.isOverflow(width: 0))
        XCTAssertFalse(ReaderColumnLayout.isOverflow(width: -1))
    }

    // MARK: - Stage geometry (no dead zones)

    func testEveryOverflowWidthIsAlsoCompact() {
        // Stage 2 implies stage 1 — the reply buttons and Load Images must
        // already be icon-only anywhere the cluster has folded away.
        XCTAssertLessThan(ReaderColumnLayout.overflowWidth, ReaderColumnLayout.compactWidth)
        XCTAssertTrue(ReaderColumnLayout.isCompact(width: ReaderColumnLayout.overflowWidth - 1))
        XCTAssertTrue(ReaderColumnLayout.isCompact(width: ReaderColumnLayout.overflowWidth))
    }

    func testCompactStageStillFitsWhereOverflowTakesOver() {
        // The icon-only stage's fixed chrome: 3 icon reply buttons (~84) +
        // spacer floor (8) + open-in-window (24) + the 7-icon triage cluster
        // (7×24 + 6×2 = 180) + icon-only Load Images (~46 incl. its leading
        // pad) + inspector (28) + 7 HStack gaps × 14 (98) + gutters (32)
        // ≈ 500pt. It must still fit at the width where the overflow stage
        // takes over, or a band of widths would shove content past the pane
        // edge between the stages.
        XCTAssertGreaterThanOrEqual(ReaderColumnLayout.overflowWidth, 500)
    }

    func testFullLayoutOnlyRendersWhenLabelsActuallyFit() {
        // The labeled stage needs ~710pt (the compact chrome above, plus the
        // Reply / Reply All / Forward labels ~215 and the labeled Load Images
        // pill ~130 in place of their icon forms). The fold must come at or
        // before that, or the labels wrap onto a second line — the exact
        // field screenshot this threshold fixes (the old 640 left a 640–710
        // wrapping band).
        XCTAssertGreaterThanOrEqual(ReaderColumnLayout.compactWidth, 710)
    }
}

import XCTest
@testable import Vireo

/// `ReaderToolbarPartition.decide` — the pure "which actions render where"
/// rule behind the 0.0.76 reader toolbar decluttering pass. Pins the full
/// truth table so a future change to `ReaderColumnLayout`'s width thresholds
/// (or a new message state) can't silently move an action between the
/// always-visible file cluster and the labeled More menu.
final class ReaderToolbarPartitionTests: XCTestCase {

    // MARK: - Draft

    func test_draft_isAlwaysDraftOnly_regardlessOfWidth() {
        XCTAssertEqual(ReaderToolbarPartition.decide(isDraft: true, isFallen: false, columnWidth: 1200),
                       .draftOnly)
        XCTAssertEqual(ReaderToolbarPartition.decide(isDraft: true, isFallen: false, columnWidth: 300),
                       .draftOnly)
        // isFallen is meaningless on a draft — isDraft wins outright.
        XCTAssertEqual(ReaderToolbarPartition.decide(isDraft: true, isFallen: true, columnWidth: 1200),
                       .draftOnly)
    }

    func test_draftOnly_showsNoMoreMenu() {
        XCTAssertFalse(ReaderToolbarPartition.draftOnly.showsMoreMenu)
        XCTAssertFalse(ReaderToolbarPartition.draftOnly.moreMenuIncludesFileCluster)
    }

    // MARK: - Fallen

    func test_fallen_wideColumn_isNotOverflowed() {
        XCTAssertEqual(ReaderToolbarPartition.decide(isDraft: false, isFallen: true, columnWidth: 1200),
                       .fallen(overflowed: false))
    }

    func test_fallen_narrowColumn_isOverflowed() {
        XCTAssertEqual(ReaderToolbarPartition.decide(isDraft: false, isFallen: true, columnWidth: 300),
                       .fallen(overflowed: true))
    }

    func test_fallen_neverShowsTheMoreMenu() {
        // Fallen's own overflow menu is a SEPARATE small pulldown
        // (`fallenOverflowMenu`), not the labeled More menu.
        XCTAssertFalse(ReaderToolbarPartition.fallen(overflowed: false).showsMoreMenu)
        XCTAssertFalse(ReaderToolbarPartition.fallen(overflowed: true).showsMoreMenu)
    }

    // MARK: - Standard (the common case)

    func test_standard_wideColumn_fileClusterVisible() {
        XCTAssertEqual(ReaderToolbarPartition.decide(isDraft: false, isFallen: false, columnWidth: 1200),
                       .standard(fileClusterVisible: true))
    }

    func test_standard_atOverflowThreshold_fileClusterStillVisible() {
        XCTAssertEqual(
            ReaderToolbarPartition.decide(isDraft: false, isFallen: false,
                                          columnWidth: ReaderColumnLayout.overflowWidth),
            .standard(fileClusterVisible: true))
    }

    func test_standard_belowOverflowThreshold_fileClusterFolds() {
        XCTAssertEqual(
            ReaderToolbarPartition.decide(isDraft: false, isFallen: false,
                                          columnWidth: ReaderColumnLayout.overflowWidth - 1),
            .standard(fileClusterVisible: false))
    }

    func test_standard_alwaysShowsTheMoreMenu() {
        XCTAssertTrue(ReaderToolbarPartition.standard(fileClusterVisible: true).showsMoreMenu)
        XCTAssertTrue(ReaderToolbarPartition.standard(fileClusterVisible: false).showsMoreMenu)
    }

    func test_standard_moreMenuIncludesFileCluster_onlyWhenClusterIsHidden() {
        XCTAssertFalse(ReaderToolbarPartition.standard(fileClusterVisible: true).moreMenuIncludesFileCluster)
        XCTAssertTrue(ReaderToolbarPartition.standard(fileClusterVisible: false).moreMenuIncludesFileCluster)
    }

    // MARK: - Unmeasured width never flashes a folded stage

    func test_unmeasuredWidth_standard_showsFileClusterVisible() {
        // ReaderColumnLayout.isOverflow(width: 0 or -1) reads false — the
        // toolbar must render its full layout before the first geometry pass,
        // never flash folded.
        XCTAssertEqual(ReaderToolbarPartition.decide(isDraft: false, isFallen: false, columnWidth: 0),
                       .standard(fileClusterVisible: true))
        XCTAssertEqual(ReaderToolbarPartition.decide(isDraft: false, isFallen: false, columnWidth: -1),
                       .standard(fileClusterVisible: true))
    }
}

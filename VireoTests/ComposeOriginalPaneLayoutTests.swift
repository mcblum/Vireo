import XCTest
@testable import Vireo

/// The original-pane width arithmetic (ComposeOriginalPaneLayout), drawer
/// model: the compose COLUMN is the stable element — toggling the pane
/// never resizes the editor; the panel grows/shrinks by exactly the pane +
/// divider. These pin the ruling, the editor floor, and the scrim floor.
final class ComposeOriginalPaneLayoutTests: XCTestCase {

    // MARK: - The ruling: toggling moves ONLY the drawer edge

    func testToggleChangesPanelByExactlyPanePlusDivider() {
        for window in stride(from: CGFloat(1021), through: 2400, by: 37) {
            guard let pane = ComposeOriginalPaneLayout.paneWidth(window: window) else { continue }
            let open = ComposeOriginalPaneLayout.panelWidth(window: window, paneInPlay: true, paneShown: true)
            let closed = ComposeOriginalPaneLayout.panelWidth(window: window, paneInPlay: true, paneShown: false)
            XCTAssertEqual(open - closed, pane + 1, accuracy: 0.001,
                           "drawer toggle resized the column at window=\(window)")
        }
    }

    func testColumnIsIdenticalOpenAndClosed() {
        // Structural, but pin it anyway: the closed panel IS the column.
        for window in stride(from: CGFloat(700), through: 2400, by: 100) {
            XCTAssertEqual(ComposeOriginalPaneLayout.panelWidth(window: window, paneInPlay: true, paneShown: false),
                           ComposeOriginalPaneLayout.columnWidth(window: window))
        }
    }

    // MARK: - Drawer pane (slide-in panel)

    func testNoDrawerWhenWindowTooNarrow() {
        // 560 column floor + 340 pane min + 1 divider + 120 scrim = 1021.
        XCTAssertNil(ComposeOriginalPaneLayout.paneWidth(window: 1020))
        XCTAssertNotNil(ComposeOriginalPaneLayout.paneWidth(window: 1021))
    }

    func testDrawerPaneBoundsAndScrimSurvival() {
        for window in stride(from: CGFloat(1021), through: 2600, by: 41) {
            guard let pane = ComposeOriginalPaneLayout.paneWidth(window: window) else {
                XCTFail("pane should fit at window=\(window)"); continue
            }
            XCTAssertGreaterThanOrEqual(pane, ComposeOriginalPaneLayout.paneMin)
            XCTAssertLessThanOrEqual(pane, ComposeOriginalPaneLayout.paneMax)
            let open = ComposeOriginalPaneLayout.panelWidth(window: window, paneInPlay: true, paneShown: true)
            XCTAssertGreaterThanOrEqual(window - open, ComposeOriginalPaneLayout.scrimMin,
                                        "scrim eaten at window=\(window)")
            let column = ComposeOriginalPaneLayout.columnWidth(window: window)
            XCTAssertGreaterThanOrEqual(column, ComposeOriginalPaneLayout.editorMin,
                                        "column under floor at window=\(window)")
        }
    }

    func testColumnShrinksBelowClassicOnlyAsFarAsThePaneNeeds() {
        // Mid-size window: classic wouldn't leave room, so the column gives
        // ground — but only down to what pane+scrim require.
        let window: CGFloat = 1050
        let column = ComposeOriginalPaneLayout.columnWidth(window: window)
        let classic = ComposeOriginalPaneLayout.classicPanelWidth(window: window)
        let pane = ComposeOriginalPaneLayout.paneWidth(window: window)!
        XCTAssertLessThan(column, classic)
        XCTAssertEqual(column, window - ComposeOriginalPaneLayout.scrimMin - 1 - pane, accuracy: 0.001)
        // Wide window: no reduction needed, classic == column.
        XCTAssertEqual(ComposeOriginalPaneLayout.columnWidth(window: 1600),
                       ComposeOriginalPaneLayout.classicPanelWidth(window: 1600))
    }

    // MARK: - No original in play → the classic panel, untouched

    func testClassicFormulaWhenNoOriginalInPlay() {
        for window in stride(from: CGFloat(700), through: 2400, by: 100) {
            let classic = min(max(window * 0.62, 560), 880)
            XCTAssertEqual(ComposeOriginalPaneLayout.panelWidth(window: window, paneInPlay: false, paneShown: false),
                           classic, "classic 62% formula changed at window=\(window)")
        }
    }

    func testTooNarrowWindowFallsBackToClassicEvenWithOriginal() {
        let window: CGFloat = 900   // no pane can ever fit here
        XCTAssertEqual(ComposeOriginalPaneLayout.panelWidth(window: window, paneInPlay: true, paneShown: true),
                       ComposeOriginalPaneLayout.classicPanelWidth(window: window))
    }

    // MARK: - Fixed-surface pane (pop-out compose windows)

    func testFixedSurfaceNoPaneWhenTooNarrow() {
        XCTAssertNil(ComposeOriginalPaneLayout.paneWidth(available: 560))
        XCTAssertNil(ComposeOriginalPaneLayout.paneWidth(available: 900))
        XCTAssertEqual(ComposeOriginalPaneLayout.paneWidth(available: 901), 340)
    }

    func testFixedSurfaceEditorKeepsItsFloor() {
        for available in stride(from: CGFloat(600), through: 2400, by: 37) {
            guard let pane = ComposeOriginalPaneLayout.paneWidth(available: available) else { continue }
            XCTAssertGreaterThanOrEqual(available - pane - 1, ComposeOriginalPaneLayout.editorMin,
                                        "editor squeezed below floor at available=\(available)")
            XCTAssertLessThanOrEqual(pane, ComposeOriginalPaneLayout.paneMax)
        }
    }

    func testFixedSurfacePaneScalesBetweenBounds() {
        XCTAssertEqual(ComposeOriginalPaneLayout.paneWidth(available: 1200), 456)
        XCTAssertEqual(ComposeOriginalPaneLayout.paneWidth(available: 2000), 560)
    }
}

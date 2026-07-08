import XCTest

/// The composer renders and dismisses — the "app doesn't render" class for the
/// single most important surface.
final class ComposerSmokeTests: VireoUITestCase {

    /// ⌘N opens the compose panel (To field appears); the minimize control
    /// dismisses it. An empty draft leaves no pill and needs no discard
    /// confirmation (AppState.minimizeCompose drops empty drafts), so dismissal
    /// must land back on the empty state. (Esc is wired to the same button via
    /// .keyboardShortcut(.cancelAction) but loses to field focus under
    /// synthesized events — the button click is the deterministic path.)
    func testComposerOpensAndDismisses() throws {
        launchApp()
        waitForEmptyStateReady()   // splash gone — the panel animates over the window

        app.typeKey("n", modifierFlags: .command)
        let toLabel = app.staticTexts["To"]
        XCTAssertTrue(toLabel.waitForExistence(timeout: 10), "⌘N did not open the composer (no To field)")

        let minimize = app.buttons["compose.minimize"]
        XCTAssertTrue(minimize.waitForExistence(timeout: 5), "compose minimize control missing")
        minimize.click()
        XCTAssertTrue(poll(timeout: 10) { !toLabel.exists },
                      "composer did not dismiss (empty draft should close without a pill)")
    }
}

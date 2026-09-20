import XCTest

/// The composer renders and dismisses — the "app doesn't render" class for the
/// single most important surface.
final class ComposerSmokeTests: VireoUITestCase {

    /// ⌘N opens the compose panel (To field appears) and it dismisses again.
    /// An empty draft leaves no pill and needs no discard confirmation
    /// (`AppState.discard` on an empty draft, like `minimizeCompose`, just
    /// drops it), so dismissal must land back on the empty state.
    ///
    /// DISCARD is the control under test, not Save + Close: since 0.0.81 the
    /// latter is disabled while a draft is empty — it promises a save there is
    /// nothing to make — so an empty composer's ways out are Discard, Esc, and
    /// the backdrop. (Esc is bound to whichever of the two is live, but loses
    /// to field focus under synthesized events, so the click is the
    /// deterministic path.)
    func testComposerOpensAndDismisses() throws {
        launchApp()
        waitForEmptyStateReady()   // splash gone — the panel animates over the window

        app.typeKey("n", modifierFlags: .command)
        let toLabel = app.staticTexts["To"]
        XCTAssertTrue(toLabel.waitForExistence(timeout: 10), "⌘N did not open the composer (no To field)")

        let saveAndClose = app.buttons["compose.minimize"]
        XCTAssertTrue(saveAndClose.waitForExistence(timeout: 5), "compose Save + Close control missing")
        XCTAssertFalse(saveAndClose.isEnabled, "Save + Close must be off with nothing to save")

        let discard = app.buttons["compose.discard"]
        XCTAssertTrue(discard.waitForExistence(timeout: 5), "compose discard control missing")
        discard.click()
        XCTAssertTrue(poll(timeout: 10) { !toLabel.exists },
                      "composer did not dismiss (empty draft should close without a pill)")
    }
}

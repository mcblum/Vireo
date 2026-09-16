import XCTest

/// The search bar renders and takes input. Needs an account (the message-list
/// column only exists with accounts) — seeded through the app's own Settings ▸
/// Advanced JSON editor, because the sandboxed runner can't pre-write files
/// into the isolated data dir (see VireoUITestCase). Bonus coverage: the raw
/// JSON editor's apply path gets exercised end-to-end.
final class SearchSmokeTests: VireoUITestCase {

    /// Typed text arrives intact (no focus stealing) and the clear button
    /// empties the field.
    func testSearchFieldAcceptsAndClearsText() throws {
        launchApp()
        waitForEmptyStateReady()
        seedAccountViaAdvancedSettings()

        // The account applies live — the split view swaps the empty state for
        // the message list column, which hosts the search bar.
        let field = app.textFields["search.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 20),
                      "search field missing after seeding an account")
        XCTAssertTrue(poll(timeout: 30) { field.isEnabled && field.isHittable },
                      "search field never became interactable")

        let typed = "flightless bird"   // plain words — field:value would chip-promote
        field.click()
        field.typeText(typed)
        XCTAssertTrue(poll(timeout: 5) { (field.value as? String) == typed },
                      "typed text mangled: \(String(describing: field.value))")

        let clear = app.buttons["search.clear"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5), "clear button missing with text present")
        clear.click()
        XCTAssertTrue(poll(timeout: 5) {
            let value = field.value as? String ?? ""
            return value.isEmpty || value.hasPrefix("Search ")   // empty shows the "Search <scope>" placeholder
        }, "clear button did not empty the search field")
    }
}

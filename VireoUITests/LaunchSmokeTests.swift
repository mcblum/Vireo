import XCTest

/// Launch + isolation smoke: the app renders at all, and it renders against
/// the ISOLATED store — the safety every other test in this suite rests on.
final class LaunchSmokeTests: VireoUITestCase {

    /// App launches; main window appears; the no-accounts empty state is
    /// visible. The empty state IS the isolation proof: the developer's real
    /// config has accounts, so this state can only come from the fresh temp
    /// VIREO_DATA_DIR. (Asserted via UI on purpose — the runner never touches
    /// the data dir on disk; see VireoUITestCase.)
    func testLaunchShowsIsolatedEmptyState() throws {
        launchApp()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 20), "main window never appeared")

        let title = app.staticTexts["No mail accounts"]
        let hint = app.staticTexts["Add an account to get started."]
        XCTAssertTrue(hint.waitForExistence(timeout: 20),
                      "empty-state hint missing — app may be reading a real store")
        XCTAssertTrue(title.exists, "empty-state title missing")

        // Full readiness (splash cleared, Add Account clickable).
        waitForEmptyStateReady()
    }
}

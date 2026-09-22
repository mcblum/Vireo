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

    /// A fresh launch must show the main window with nothing on top of it.
    ///
    /// This guards a leak that once failed the whole suite: `SettingsSmokeTests`
    /// ended with Settings open, tearDown killed the app with it showing, and the
    /// next launch came up with a real Settings window (92,48,840,640) covering
    /// the empty state's "Add Account" at (570,445) — so the button `exists` and
    /// is never `isHittable`. The chain fed itself across runs and CI jobs.
    ///
    /// Deliberately uses `launchAppWithoutWindowCleanup()`: `launchApp()` closes
    /// such a window defensively, so testing through it would hide the very thing
    /// this asserts. See TESTING.md ▸ "RESOLVED: a Settings window covering the
    /// empty state".
    func testFreshLaunchHasNothingOverTheMainWindow() throws {
        let a = launchAppWithoutWindowCleanup()
        XCTAssertFalse(settingsWindowIsOnScreen(a), """
            a Settings window is on screen after a fresh launch, with nothing having \
            opened it. It covers the main window's empty-state CTA. Whole-app tree:
            \(a.debugDescription)
            """)
    }
}

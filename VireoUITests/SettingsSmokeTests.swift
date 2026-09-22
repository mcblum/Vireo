import XCTest

/// Settings window: every tab present and clickable, and the Signatures pane's
/// create → type → autosave loop actually persists (to the ISOLATED data dir).
///
/// One test method = one app launch on purpose (see MenuBarSmokeTests): the
/// tab walk and the signature flow share one Settings window.
final class SettingsSmokeTests: VireoUITestCase {

    /// Every settings pane the app defines, in sidebar order — i.e. the flattened
    /// `SettingsView.Tab.sections`. Hand-maintained on purpose: this target can't
    /// import the app module, and the whole point is to pin what a user actually
    /// sees against an independent list. `SettingsTabTests` (unit) pins
    /// `sections` against the `Tab` enum; this pins the rendered sidebar against
    /// `sections`. Keep in step when a pane is added, renamed or dropped.
    ///
    /// This list was last correct on 2026-07-06. "Folders" and "Groups" had gone
    /// by then and "Assistant" had become "AI Assistant"; seven panes have been
    /// added since. Nothing caught it because the job is manual — see TESTING.md.
    private static let tabs = ["Appearance", "Updates",                                 // App
                               "Accounts", "Servers",                                   // Mail
                               "Signatures", "Templates", "Mailing Lists", "Contacts",  // Composing
                               "Spam", "Subscriptions", "AI Assistant", "Workflows",    // Filtering
                               "Notifications", "MCP",                                  // Notifications & Access
                               "Backups",                                               // Backups
                               "Diagnostics", "Advanced"]                               // Privacy & Advanced

    func testSettingsTabsAndSignatureAutosave() throws {
        launchApp()
        waitForEmptyStateReady()
        let settings = openSettings()

        // Every pane has a sidebar row, and the row is clickable. `settingsTab`
        // asserts existence itself — with the window's AX tree in the failure —
        // and scrolls the row into view first.
        for name in Self.tabs {
            settingsTab(name, in: settings).click()
        }

        // Signatures: the empty state renders, with the CTA.
        settingsTab("Signatures", in: settings).click()
        XCTAssertTrue(settings.staticTexts["No signatures yet"].waitForExistence(timeout: 5),
                      "Signatures empty state missing")
        let newButton = settings.buttons["New Signature"]
        XCTAssertTrue(newButton.exists, "New Signature button missing from the empty state")

        // New Signature → a row + the editor appear.
        newButton.click()
        let editor = settings.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5), "signature editor did not appear")
        XCTAssertTrue(settings.staticTexts["New Signature"].exists, "signature row missing")

        // Type → debounced (~0.5s) autosave lands as Signatures/<uuid>.body
        // under the isolated dataDir, a keyed archive whose bytes contain the
        // ASCII marker. The sandboxed runner may READ /tmp (read-only "/"
        // exception) — poll, never a fixed sleep.
        let marker = "vireo ui smoke autosave"
        editor.click()
        editor.typeText(marker)

        let signaturesDir = dataDir.appendingPathComponent("Signatures")
        let saved = poll(timeout: 10) {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: signaturesDir, includingPropertiesForKeys: nil) else { return false }
            return files.contains { url in
                guard url.pathExtension == "body",
                      let data = try? Data(contentsOf: url) else { return false }
                return data.range(of: Data(marker.utf8)) != nil
            }
        }
        XCTAssertTrue(saved, "typed signature text never autosaved to \(signaturesDir.path)")

        // And the editor still shows it (no lost-keystroke weirdness).
        XCTAssertTrue((editor.value as? String)?.contains(marker) == true,
                      "typed text vanished from the signature editor")

        // Close Settings before the app is terminated. THIS IS THE LEAK that
        // started the whole covering-window saga: this test used to end with
        // Settings open, the app was then killed in tearDown with it showing,
        // and the next launch came up with Settings in front of the main window
        // — covering the empty-state CTA and failing every later test at
        // `waitForEmptyStateReady`. The chain then fed itself across runs and
        // even across CI jobs. `launchApp()` also closes such a window
        // defensively, but not leaving one behind is the actual fix.
        settings.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(poll(timeout: 5) { !settings.exists || settings.frame.isEmpty },
                      "Settings did not close at the end of the test — the next launch will "
                      + "come up with it covering the main window")
    }
}

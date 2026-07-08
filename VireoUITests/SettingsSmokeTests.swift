import XCTest

/// Settings window: every tab present and clickable, and the Signatures pane's
/// create → type → autosave loop actually persists (to the ISOLATED data dir).
///
/// One test method = one app launch on purpose (see MenuBarSmokeTests): the
/// tab walk and the signature flow share one Settings window.
final class SettingsSmokeTests: VireoUITestCase {

    /// Every settings tab the app defines, in UI order (SettingsView.Tab).
    private static let tabs = ["Accounts", "Servers", "Folders", "Groups", "Signatures",
                               "Spam", "Assistant", "Notifications", "MCP", "Advanced"]

    func testSettingsTabsAndSignatureAutosave() throws {
        launchApp()
        waitForEmptyStateReady()
        let settings = openSettings()

        // Every tab exists and is clickable.
        for name in Self.tabs {
            let tab = settingsTab(name, in: settings)
            XCTAssertTrue(tab.waitForExistence(timeout: 5), "Settings tab \(name) missing")
            tab.click()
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
    }
}

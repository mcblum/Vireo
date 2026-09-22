import XCTest

/// The regression class that motivated this suite: menu items that silently
/// fail to appear (Save As… shipped twice via `CommandGroup(replacing:
/// .saveItem)`, which doesn't exist in non-document apps, so it rendered
/// NOTHING). Opens the real menus and asserts the items exist.
///
/// One test method = one app launch on purpose: all three menus are read-only
/// assertions against the same fresh-launch state, and every extra launch is
/// ~10s of suite time.
final class MenuBarSmokeTests: VireoUITestCase {

    func testMenusContainExpectedItems() throws {
        launchApp()

        // File ▸ New Message / Save As… / Print… — Save As/Print exist but are
        // disabled with no selection (correct — they must be THERE though).
        let file = openMenu("File")
        let newMessage = file.menuItems["New Message"]
        XCTAssertTrue(newMessage.waitForExistence(timeout: 5), "File ▸ New Message missing")
        XCTAssertTrue(newMessage.isEnabled, "File ▸ New Message should be enabled")

        let saveAs = file.menuItems["Save As…"]
        XCTAssertTrue(saveAs.exists, "File ▸ Save As… missing — the CommandGroup(.saveItem) regression")
        XCTAssertFalse(saveAs.isEnabled, "File ▸ Save As… should be disabled with no selection")

        let print = file.menuItems["Print…"]
        XCTAssertTrue(print.exists, "File ▸ Print… missing")
        XCTAssertFalse(print.isEnabled, "File ▸ Print… should be disabled with no selection")
        closeMenus()

        // Message menu — the triage verbs.
        let message = openMenu("Message")
        for title in ["Reply", "Reply All", "Snooze", "Remind Me", "Archive", "Trash"] {
            XCTAssertTrue(message.menuItems[title].waitForExistence(timeout: 5),
                          "Message ▸ \(title) missing")
        }
        // The plain verbs must be disabled with no selection (Snooze/Remind Me
        // are submenus — AX enabled-state on those is flaky, existence is the bar).
        for title in ["Reply", "Reply All", "Archive", "Trash"] {
            XCTAssertFalse(message.menuItems[title].isEnabled,
                           "Message ▸ \(title) should be disabled with no selection")
        }
        closeMenus()

        // Help menu — the custom, working entries, and NOT the synthesized
        // "Vireo Help" (which opened a non-existent help book). "Setup Wizard…"
        // was "Setup Assistant…" until 0.0.26 (renamed because it kept being
        // mistaken for the AI assistant); the app's own --smoke list moved, this
        // one didn't, and nothing noticed for 55 releases because this suite is
        // manual-only. Keep the two lists in step: Vireo/App/SmokeTest.swift.
        let help = openMenu("Help")
        for title in ["What's New in Vireo", "Setup Wizard…", "Report an Issue…"] {
            XCTAssertTrue(help.menuItems[title].waitForExistence(timeout: 5),
                          "Help ▸ \(title) missing")
        }
        XCTAssertFalse(help.menuItems["Vireo Help"].exists,
                       "the broken default Vireo Help item is back")
        closeMenus()
    }
}

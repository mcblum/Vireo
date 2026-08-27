import AppKit

/// In-app `--smoke` self-test: launch Vireo with `--smoke` and it walks the real
/// menu bar, windows, and Settings panes, asserts the expected structure is there,
/// prints `[smoke] PASS/FAIL …` lines, and exits (0 = all pass, 1 = something's
/// missing). No UI automation, no TCC prompts, no focus theft — ~2s and gone.
///
/// This is the CI-safe *everyday* layer that catches the "a feature silently
/// stopped rendering" regression class (a menu item that fails to build, a Settings
/// tab dropped from the picker). The heavier XCUITest suite
/// (`scripts/ui-smoke.sh`, explicit-run-only — it steals the desktop) stays for
/// deep interaction flows on a VM or spare Mac.
enum SmokeTest {
    static var isActive: Bool { CommandLine.arguments.contains("--smoke") }

    /// The Settings tabs the smoke asserts, by EXACT Tab raw value. Static so
    /// the unit suite (which CI always runs, unlike the smoke jobs) pins every
    /// name against `SettingsView.Tab` — a tab rename now fails the suite
    /// instead of silently failing a smoke nobody was running (the "Assistant"
    /// → "AI Assistant" drift shipped unnoticed for 3 releases).
    static let expectedSettingsPanes =
        ["Accounts", "Appearance", "AI Assistant", "MCP", "Backups", "Diagnostics", "Advanced",
         "Mailing Lists"]

    /// Render probes: views that must not silently stop rendering flip these from
    /// `onAppear`. In-process AX-tree walking was tried and doesn't work headlessly
    /// (SwiftUI only materializes its AX elements for a real AX client), so the
    /// views self-report instead — an unfired probe means the view was never
    /// inserted, which is exactly the regression class this file exists to catch.
    @MainActor static var updatePillDidRender = false

    /// Poll until the SwiftUI-built menu bar is populated (commands install during
    /// launch, not synchronously), then assert and exit. Safe to call repeatedly
    /// from `applicationDidFinishLaunching` — it schedules itself.
    @MainActor
    static func runAndExit() {
        // Wait (bounded) for the main menu + main window to exist before asserting,
        // so we test the real launched structure rather than a half-built menu bar.
        pollThenCheck(attemptsRemaining: 40)
    }

    @MainActor
    private static func pollThenCheck(attemptsRemaining: Int) {
        let menuReady = (NSApp.mainMenu?.items.count ?? 0) > 2
        let windowReady = NSApp.windows.contains { $0.isVisible && $0.contentView != nil }
        // Second-instance launches sometimes never receive the "open" Apple
        // Event that makes SwiftUI materialize the WindowGroup window —
        // LaunchServices can route it to an ALREADY-RUNNING Vireo (the dev
        // machine's daily driver) instead, leaving this process windowless
        // with an idle main thread. Smoke must test the window, so after 1s
        // of nothing it nudges the reopen path itself — exactly what a Dock
        // click triggers, and SwiftUI answers it by opening the window.
        if !windowReady, attemptsRemaining == 30 {
            print("[smoke] no window after 1s — sending the reopen event to self")
            let target = NSAppleEventDescriptor(processIdentifier: ProcessInfo.processInfo.processIdentifier)
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                                               eventID: AEEventID(kAEReopenApplication),
                                               targetDescriptor: target,
                                               returnID: AEReturnID(kAutoGenerateReturnID),
                                               transactionID: AETransactionID(kAnyTransactionID))
            AESendMessage(event.aeDesc, nil, AESendMode(kAENoReply), kAEDefaultTimeout)
        }
        if (menuReady && windowReady) || attemptsRemaining <= 0 {
            check()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                pollThenCheck(attemptsRemaining: attemptsRemaining - 1)
            }
        }
    }

    @MainActor
    private static func check() {
        var failures = 0
        func assert(_ name: String, _ condition: Bool) {
            if !condition { failures += 1 }
            print("[smoke] \(condition ? "PASS" : "FAIL") — \(name)")
        }

        let menu = NSApp.mainMenu
        assert("main menu present", menu != nil)

        // Top-level custom menu that has silently failed to render before.
        assert("Message menu (top level)", menu?.items.contains { $0.title == "Message" } ?? false)

        // Menu items across the whole tree — the regression class is an item that
        // stops building, so search recursively by title.
        let expectedItems = [
            "New Message",              // File
            "Save As…",                 // File
            "Print…",                   // File
            "Find…",                    // Edit ▸ Find
            "Keyboard Shortcuts…",      // Edit
            "Reply",                    // Message
            "Reply All",                // Message
            "Check for Updates…",       // app menu
            "What's New in Vireo",      // Help
            "Setup Wizard…",            // Help
            "Report an Issue…",         // Help
        ]
        for title in expectedItems {
            assert("menu item: \(title)", menuContains(title, in: menu))
        }

        // A visible main window exists (not just off-screen scaffolding).
        assert("main window visible",
               NSApp.windows.contains { $0.isVisible && $0.contentView != nil })

        // Settings panes — structural check on the tab set (opening the window
        // headlessly is fiddly; the enum IS the source of truth for what renders).
        // The expected list lives on `expectedSettingsPanes` so the unit suite
        // pins it against the Tab enum — see its doc comment.
        let tabs = Set(SettingsView.Tab.allCases.map(\.id))
        for expected in Self.expectedSettingsPanes {
            assert("settings pane: \(expected)", tabs.contains(expected))
        }

        // Sidebar update pill — the one piece of update UI (see App/Updater.swift's
        // history of it silently never rendering). `--demo-update-pill` stages a
        // fake ready-update at launch; the pill's onAppear flips the probe, so an
        // unfired probe means the sidebar gate stopped inserting it.
        // Both variants get a probe: the DOWNLOADED pill ("Relaunch to update") and
        // the found-only pill ("Install now" / "On quit"). They are separate views
        // behind a flag, so one rendering says nothing about the other — and this
        // whole surface is only otherwise reachable by living through a real
        // release cycle, which is how it stayed broken from 0.0.34 to 0.0.50.
        if CommandLine.arguments.contains("--demo-update-pill") {
            assert("update pill renders (demo-staged, downloaded)", updatePillDidRender)
        }
        if CommandLine.arguments.contains("--demo-update-pill-found") {
            assert("update pill renders (demo-staged, found-not-downloaded)", updatePillDidRender)
        }

        print("[smoke] \(failures == 0 ? "ALL PASS" : "\(failures) FAILED")")
        exit(failures == 0 ? 0 : 1)
    }

    /// Recursively search an NSMenu tree for an item with the given title.
    private static func menuContains(_ title: String, in menu: NSMenu?) -> Bool {
        guard let menu else { return false }
        for item in menu.items {
            if item.title == title { return true }
            if menuContains(title, in: item.submenu) { return true }
        }
        return false
    }
}

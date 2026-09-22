import XCTest
import AppKit

/// Shared launch harness for the UI smoke suite.
///
/// ⚠️ EXPLICIT-RUN-ONLY: this suite runs synthesized UI on the CURRENT
/// desktop — it steals focus, moves windows, and quits any running Vireo.
/// Run it only when you are not using the machine, or on a CI runner
/// (`scripts/ui-smoke.sh`; the CI job is manual-trigger only).
///
/// ISOLATION (critical): every test launches the real app with `VIREO_DATA_DIR`
/// pointing at a fresh per-test path under /tmp, so the app under test starts
/// with zero accounts, zero mail, and never reads or writes the developer's
/// real store (`~/Library/Application Support/Vireo`, `~/Mail`). Auto-sync,
/// draft restore, and reminder timers are additionally disabled via the app's
/// documented test-host guard (`AppState.startAutoSync` returns early when
/// `XCTestConfigurationFilePath` is present in the environment).
///
/// WHO TOUCHES THE DATA DIR — the sandbox/TCC dance, learned the hard way:
/// - The generated XCTRunner is APP-SANDBOXED (write-denied outside its own
///   container, /tmp included) but holds a read-only exception for "/".
/// - The app under test is NOT sandboxed — but if it writes inside ANOTHER
///   app's container (e.g. the runner's temp dir), macOS raises a TCC
///   "access data from other apps" prompt PER LAUNCH. Never do that.
/// - So: the RUNNER only composes the /tmp path string and READS files under
///   it (asserts); the APP creates the directory itself on launch
///   (BundledTools.supportDirectory mkdirs the override) and does all writing.
///   Cleanup is best-effort — the sandboxed runner usually can't delete /tmp
///   entries; leftovers are a few KB each and macOS purges /tmp periodically.
///
/// What still touches the real user session — documented in TESTING.md:
/// - UserDefaults (window frame, column widths, what's-new gate): the app uses
///   the standard defaults domain; `VIREO_DATA_DIR` can't relocate it. Launch
///   arguments override the read that matters (`-onboardingCompleted YES`), and
///   the window-resize test restores the frame it perturbs.
/// - Launching the app under test quits any already-running Vireo instance
///   (same bundle id) — XCUITest behavior, unavoidable.
/// - The account-seeding helper uses the general pasteboard (saves and
///   restores its plain-text contents).
class VireoUITestCase: XCTestCase {

    private static let appBundleID = "io.nationalmachine.vireo"

    /// The per-test isolated data root the app under test is pointed at.
    /// A path string only, from the runner's perspective — see the class note.
    private(set) var dataDir: URL!
    private(set) var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        terminateStrayInstances()
        dataDir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("vireo-ui-smoke-\(UUID().uuidString)", isDirectory: true)
        // Deliberately NOT created here — the app creates it on launch.
    }

    override func tearDownWithError() throws {
        app?.terminate()            // no-op when already gone
        terminateStrayInstances()   // a failed launch leaves a background instance
        // Best-effort: the sandboxed runner usually can't delete under /tmp.
        if let dataDir { try? FileManager.default.removeItem(at: dataDir) }
    }

    /// A launch that failed automation check-in (or a crashed test) leaves the
    /// app running in the background — and a second live instance of the bundle
    /// id makes every later XCUIApplication query ambiguous ("Application does
    /// not have a process ID"), cascading failures down the whole suite. Sweep
    /// before every launch and after every test (best-effort under sandbox).
    private func terminateStrayInstances() {
        let running = { NSRunningApplication.runningApplications(withBundleIdentifier: Self.appBundleID) }
        guard !running().isEmpty else { return }
        running().forEach { $0.forceTerminate() }
        _ = poll(timeout: 10) { running().isEmpty }
    }

    // MARK: - Launching

    /// Launch the real app against the isolated data dir. Call again after
    /// `terminate()` for relaunch scenarios.
    @discardableResult
    func launchApp() -> XCUIApplication {
        let a = launchAppWithoutWindowCleanup()
        dismissWhatsNewIfPresent(a)
        closeWindowsOverMainWindow(a)
        return a
    }

    /// Launch with no post-launch tidying, for the one test that must observe the
    /// app's real launch state (`LaunchSmokeTests
    /// .testFreshLaunchHasNothingOverTheMainWindow`). Everything else wants
    /// `launchApp()`; this exists so the covering-window workaround cannot hide
    /// the thing it works around.
    @discardableResult
    func launchAppWithoutWindowCleanup() -> XCUIApplication {
        let a = XCUIApplication()
        a.launchEnvironment["VIREO_DATA_DIR"] = dataDir.path
        // The app's test-host guard (AppState.startAutoSync): presence of this
        // variable — any value — disables auto-sync/draft-restore/reminders, so
        // the launched app never spawns mbsync/notmuch against anything.
        a.launchEnvironment["XCTestConfigurationFilePath"] = "1"
        // Arguments-domain defaults override (read-only, never persisted): a
        // fresh CI user would otherwise get the onboarding wizard over the
        // empty state and every window assertion would fail.
        a.launchArguments += ["-onboardingCompleted", "YES"]
        // Ask macOS not to restore windows on relaunch. Kept as belt-and-braces
        // hygiene for a UI suite, NOT as the fix it was first added as: it was
        // tried against the covering-Settings-window defect and made no
        // difference (CI job 5269), which is one of the reasons restoration is
        // ruled out as that defect's cause. See closeWindowsOverMainWindow.
        // NO = "close windows when quitting", i.e. restore nothing.
        a.launchArguments += ["-NSQuitAlwaysKeepsWindows", "NO"]
        a.launch()
        app = a
        // launch() returns as soon as the process starts; wait until the app is
        // actually frontmost so the first query never races a background launch.
        XCTAssertTrue(a.wait(for: .runningForeground, timeout: 30),
                      "app never reached the foreground after launch")
        return a
    }

    /// Close any Settings window that is on screen at launch, so it cannot cover
    /// the main window for the rest of the test.
    ///
    /// Defence in depth, not the fix. The fix is that `SettingsSmokeTests` now
    /// closes Settings before the app is terminated; this catches the case where
    /// some run still leaves one open, so a single stuck run cannot poison every
    /// later one — which is exactly what happened, across runs AND across CI jobs.
    ///
    /// The window is real, not a phantom: frame (92,48,840,640), non-empty and
    /// hittable, sitting over the empty-state "Add Account" at (570,445), which
    /// therefore `exists` and is never `isHittable`. Check geometry, not mere
    /// existence — SwiftUI builds every `Window(id:)` scene's AppKit window at
    /// launch, so an `exists`-only test is true on a healthy launch and briefly
    /// made this suite report 7/7 red.
    ///
    /// See TESTING.md for the full write-up, including why "no saved application
    /// state directory" was NOT valid evidence against window restoration.
    @discardableResult
    private func closeWindowsOverMainWindow(_ a: XCUIApplication) -> Bool {
        let settings = a.windows["Settings"]
        guard settings.exists, !settings.frame.isEmpty, settings.isHittable else { return false }
        let close = settings.buttons[XCUIIdentifierCloseWindow].firstMatch
        if close.exists { close.click() } else { a.typeKey("w", modifierFlags: .command) }
        _ = poll(timeout: 5) { !settings.exists || settings.frame.isEmpty }
        return true
    }

    /// Is a Settings window on screen right now? Used by the dedicated launch
    /// invariant test, which must observe the state BEFORE the workaround runs.
    func settingsWindowIsOnScreen(_ a: XCUIApplication) -> Bool {
        let settings = a.windows["Settings"]
        return settings.exists && !settings.frame.isEmpty && settings.isHittable
    }

    // MARK: - Readiness

    /// The no-accounts empty state, visible AND clickable — which doubles as
    /// the isolation proof (the developer's real config has accounts; only the
    /// fresh VIREO_DATA_DIR can produce this state) and as the launch-splash
    /// gate (the overlay covers the window for ~3s and swallows hits).
    func waitForEmptyStateReady(timeout: TimeInterval = 30) {
        let addAccount = app.buttons["Add Account"].firstMatch
        XCTAssertTrue(addAccount.waitForExistence(timeout: timeout),
                      "no-accounts empty state never appeared — is the app reading the real store?")
        waitUntilHittable(addAccount, timeout: timeout)
    }

    /// Wait for the launch splash to clear when an element must be interactable.
    ///
    /// On failure, dump the WHOLE app's accessibility tree, not just the element.
    /// "never became hittable" has several very different causes — another window
    /// in front of the one under test (Settings restored on relaunch), a window
    /// positioned off-screen, a zero-width column from leaked layout defaults, or
    /// the splash genuinely stuck — and they are indistinguishable without seeing
    /// the windows and their frames. The old message guessed ("launch splash
    /// stuck?") and the guess is checkable: `AppState` hard-dismisses the overlay
    /// on an 8s timer, so a 30s wait is never the splash.
    func waitUntilHittable(_ element: XCUIElement, timeout: TimeInterval = 30,
                           file: StaticString = #filePath, line: UInt = #line) {
        guard !poll(timeout: timeout, { element.isHittable }) else { return }
        XCTFail("""
            \(element) exists but never became hittable within \(Int(timeout))s. \
            NOT the launch splash (AppState dismisses it on a hard 8s timeout) — look \
            for a second window in front, an off-screen frame, or a collapsed column \
            restored from the shared UserDefaults domain. Whole-app accessibility tree:
            \(app.debugDescription)
            """, file: file, line: line)
    }

    /// Deterministic condition poll — no sleep-guessing.
    @discardableResult
    func poll(timeout: TimeInterval = 10, interval: TimeInterval = 0.1,
              _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(interval))
        }
        return condition()
    }

    // MARK: - Menus

    /// Open a top-level menu for real (so enabled-state reflects what the user
    /// sees) and return the menu bar item to query items on. Balance with
    /// `closeMenus()`.
    func openMenu(_ title: String) -> XCUIElement {
        let item = app.menuBars.menuBarItems[title]
        XCTAssertTrue(item.waitForExistence(timeout: 10), "menu bar has no \(title) menu")
        item.click()
        return item
    }

    func closeMenus() {
        app.typeKey(.escape, modifierFlags: [])
    }

    // MARK: - Settings

    /// ⌘, opens Settings; returns the window.
    func openSettings() -> XCUIElement {
        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10), "⌘, did not open the Settings window")
        return settings
    }

    /// Candidate queries for one Settings pane row, most-likely first.
    ///
    /// Settings was a segmented `Picker` (AX: a radio group) when this suite was
    /// written; 0.0.26 replaced it with a `NavigationSplitView` source list
    /// (`SettingsView.body`), which AppKit backs with an `NSOutlineView` — so the
    /// rows are outline rows whose label is a child static text, and a
    /// `radioButtons` query matches nothing. Both shapes stay listed: the point
    /// of this suite is that the row is REACHABLE, not which role it wears.
    ///
    /// Deliberately scoped to the sidebar's own container. A bare
    /// `settings.staticTexts[name]` would also match headings in the detail pane
    /// ("Accounts", "Spam", …), so a genuinely unreachable sidebar would resolve
    /// to a random label and click nothing — the test would go green over a real
    /// accessibility regression. Don't add one.
    private static func tabCandidates(_ name: String, in settings: XCUIElement) -> [XCUIElement] {
        // A pane row and a SECTION HEADER can carry the same text — "Backups" is
        // both a section and the pane inside it — and a plain
        // `staticTexts["Backups"]` matches both, which fails resolution with
        // "Multiple matching elements found" (CI job 5278). The AX tree separates
        // them: a pane row's label is the element's VALUE, sitting directly in
        // the cell, while a section header's is its LABEL, wrapped in a Group.
        // So match on value first — semantically the right key, and unambiguous.
        [settings.outlines.staticTexts.matching(NSPredicate(format: "value == %@", name)).firstMatch,
         settings.tables.staticTexts.matching(NSPredicate(format: "value == %@", name)).firstMatch,
         settings.outlines.cells[name],
         settings.tables.cells[name],
         settings.radioButtons[name],               // segmented Picker (→0.0.26)
         settings.segmentedControls.buttons[name],
         settings.buttons[name]]
    }

    /// The Settings sidebar row for a pane, waited for and scrolled into view.
    ///
    /// Fails with the window's real accessibility tree rather than XCUITest's
    /// "No matches found for Descendants matching type RadioButton", which is
    /// what this drifted to and which says nothing about what IS there.
    @discardableResult
    func settingsTab(_ name: String, in settings: XCUIElement, timeout: TimeInterval = 10,
                     file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        var resolved: XCUIElement?
        _ = poll(timeout: timeout) {
            resolved = Self.tabCandidates(name, in: settings).first { $0.exists }
            return resolved != nil
        }
        guard let row = resolved else {
            XCTFail("""
                Settings sidebar has no row for "\(name)" after \(Int(timeout))s. Tried \
                outline/table static texts and cells, radio buttons, segment buttons and \
                plain buttons — so either the pane was renamed (update `SettingsSmokeTests.tabs`) \
                or the sidebar stopped exposing rows at all, which is a VoiceOver bug, not a \
                test bug. The Settings window's accessibility tree:
                \(settings.debugDescription)
                """, file: file, line: line)
            return settings.outlines.staticTexts[name]   // keeps the caller's message useful
        }
        scrollIntoView(row, within: settings)
        return row
    }

    /// macOS XCUITest does not scroll an off-screen element into view the way iOS
    /// does: a sidebar row below the fold `exists` but isn't `isHittable`, and
    /// `click()` on it lands nowhere. With 17 panes in seven sections the last
    /// rows fall off an 840×640 default window, so nudge the scroller first.
    func scrollIntoView(_ element: XCUIElement, within container: XCUIElement, maxScrolls: Int = 15) {
        guard element.exists, !element.isHittable else { return }
        for direction in [CGFloat(-1), CGFloat(1)] {       // down, then back up
            for _ in 0..<maxScrolls {
                container.scroll(byDeltaX: 0, deltaY: direction * 40)
                if element.isHittable { return }
            }
        }
    }

    // MARK: - Seeding

    /// One non-syncing dummy account (invalid localhost server; auto-sync is
    /// disabled anyway) for surfaces that only exist with accounts — the
    /// message-list column, the search bar.
    private static let seedConfigJSON =
        #"{"servers":[{"name":"UITest","imapHost":"127.0.0.1","imapPort":1,"smtpHost":"127.0.0.1","smtpPort":1}],"# +
        #""accounts":[{"displayName":"UI Test","address":"uitest@example.invalid","username":"uitest@example.invalid","# +
        #""server":"UITest","maildir":"uitest","keychainService":"VireoUITest"}]}"#

    /// Seed the dummy account THROUGH THE APP: Settings ▸ Advanced ▸ paste the
    /// config JSON ▸ Save. The sandboxed runner cannot pre-write config.json
    /// under /tmp, and the app must own all writes to the data dir (see the
    /// class note) — so the app's own raw-JSON editor is the seam. Pastes via
    /// the general pasteboard (typing JSON is smart-quote hazardous); saves and
    /// restores the pasteboard's plain-text contents.
    func seedAccountViaAdvancedSettings() {
        let settings = openSettings()
        settingsTab("Advanced", in: settings).click()

        let editor = settings.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5), "Advanced JSON editor missing")
        editor.click()
        app.typeKey("a", modifierFlags: .command)

        let pasteboard = NSPasteboard.general
        let previous = pasteboard.string(forType: .string)
        pasteboard.clearContents()
        pasteboard.setString(Self.seedConfigJSON, forType: .string)
        app.typeKey("v", modifierFlags: .command)

        settings.buttons["Save"].click()
        XCTAssertTrue(settings.staticTexts["Saved ✓"].waitForExistence(timeout: 5),
                      "Advanced editor did not accept the seed config")

        pasteboard.clearContents()
        if let previous { pasteboard.setString(previous, forType: .string) }

        // Close Settings, and ASSERT it closed. This used to discard the poll
        // result, so a ⌘W that missed left Settings open for the rest of the test
        // and — before restoration was disabled above — for every later launch
        // too. A silent best-effort cleanup is how that stayed invisible.
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(poll(timeout: 5) { !settings.exists },
                      "⌘W did not close the Settings window after seeding")
    }

    // MARK: - Windows

    /// "What's New" auto-opens once per version on a user account that hasn't
    /// seen this build (fresh CI user). Close it so tests start from the main
    /// window; on the dev machine this is a no-op.
    private func dismissWhatsNewIfPresent(_ app: XCUIApplication) {
        let whatsNew = app.windows["What's New in Vireo"]
        guard whatsNew.waitForExistence(timeout: 1.5) else { return }
        let close = whatsNew.buttons[XCUIIdentifierCloseWindow].firstMatch
        if close.exists { close.click() } else { app.typeKey("w", modifierFlags: .command) }
        _ = poll(timeout: 5) { !whatsNew.exists }
    }
}

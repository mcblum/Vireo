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
        a.launch()
        app = a
        // launch() returns as soon as the process starts; wait until the app is
        // actually frontmost so the first query never races a background launch.
        XCTAssertTrue(a.wait(for: .runningForeground, timeout: 30),
                      "app never reached the foreground after launch")
        dismissWhatsNewIfPresent(a)
        return a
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
    func waitUntilHittable(_ element: XCUIElement, timeout: TimeInterval = 30) {
        XCTAssertTrue(poll(timeout: timeout) { element.isHittable },
                      "\(element) never became hittable (launch splash stuck?)")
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

    /// The segmented tab strip's segment for a tab name. SwiftUI's segmented
    /// Picker lands as an AX radio group on macOS, but the exact element type
    /// has shifted across OS versions — resolve leniently.
    func settingsTab(_ name: String, in settings: XCUIElement) -> XCUIElement {
        for candidate in [settings.radioButtons[name],
                          settings.segmentedControls.buttons[name],
                          settings.buttons[name]] where candidate.exists {
            return candidate
        }
        return settings.radioButtons[name]   // fails the assert with a useful name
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

        app.typeKey("w", modifierFlags: .command)   // close Settings
        _ = poll(timeout: 5) { !settings.exists }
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

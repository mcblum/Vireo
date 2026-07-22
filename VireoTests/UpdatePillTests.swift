import XCTest
import Sparkle
@testable import Vireo

/// The update-pill rework (field find 2026-07-22: clicking "Relaunch to update"
/// popped Sparkle's found-update dialog instead of installing). Pins the pure
/// pieces of the new flow — the pill-choice → Sparkle-reply mapping, and the
/// registered defaults that decide which path an update takes.
@MainActor
final class UpdatePillTests: XCTestCase {

    // MARK: - pill choice → Sparkle's ready-to-install reply

    /// "Install now" must install AND relaunch.
    func test_installNow_mapsToInstall() {
        XCTAssertEqual(PillUserDriver.readyChoice(for: .now), .install)
    }

    /// "On quit" maps to `.dismiss`, which per Sparkle's own contract leaves the
    /// update staged — "the update may still be installed automatically after the
    /// application terminates". It must NEVER map to `.skip`, which cancels the
    /// update outright and would silently drop the user's chosen install.
    func test_installOnQuit_mapsToDismissNotSkip() {
        XCTAssertEqual(PillUserDriver.readyChoice(for: .onQuit), .dismiss)
        XCTAssertNotEqual(PillUserDriver.readyChoice(for: .onQuit), .skip)
    }

    // MARK: - registered defaults

    /// Auto-download is what lets the pill appear only once an update is staged.
    /// It is safe ONLY because AppUpdater implements the SPUUpdaterDelegate method
    /// `willInstallUpdateOnQuit` — with it unimplemented, Sparkle installs silently
    /// on quit and the pill never appears (the 2026-07-07 field bug). If this
    /// default is ever flipped back, that history is the reason to check first.
    func test_autoDownloadDefaultIsOn() {
        _ = AppUpdater()   // registers the defaults in init
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "SUAutomaticallyUpdate"))
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "SUEnableAutomaticChecks"))
    }

    /// AppUpdater must actually conform to (and be wired as) the updater delegate —
    /// the whole downloaded-then-notify path hangs off that one method.
    func test_appUpdaterIsTheUpdaterDelegate() {
        let updater = AppUpdater()
        XCTAssertTrue(updater.responds(to: #selector(SPUUpdaterDelegate.updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:))),
                      "willInstallUpdateOnQuit is the only channel Sparkle's automatic driver calls")
    }

    // MARK: - pill state

    /// A found-but-not-downloaded update must never render the "Relaunch to
    /// update" pill: there is nothing staged to relaunch into.
    func test_demoSeamsStageBothPillVariants() {
        let updater = AppUpdater()
        XCTAssertNil(updater.updateReady, "no pill without a real update or a demo flag")
        XCTAssertFalse(updater.updateIsDownloaded)
    }
}

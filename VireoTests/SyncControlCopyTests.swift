import XCTest
@testable import Vireo

/// The header sync button, the View menu item and File ▸ Sync Now share this
/// wording — pin it so the three can't drift apart.
final class SyncControlCopyTests: XCTestCase {
    func testIdleOffersSyncNow() {
        XCTAssertEqual(SyncControlCopy.menuTitle(.idle), "Sync Now")
        XCTAssertTrue(SyncControlCopy.isEnabled(.idle))
        XCTAssertTrue(SyncControlCopy.buttonHelp(.idle).contains("⇧⌘N"))
    }

    func testSyncingDisablesAndSaysSo() {
        XCTAssertEqual(SyncControlCopy.menuTitle(.syncing), "Syncing…")
        XCTAssertFalse(SyncControlCopy.isEnabled(.syncing))
        XCTAssertEqual(SyncControlCopy.buttonHelp(.syncing), "Syncing…")
    }

    func testFailureStaysRetryableAndNamesTheError() {
        let failed = SyncEngine.Status.failed("timeout")
        XCTAssertTrue(SyncControlCopy.isEnabled(failed))
        XCTAssertEqual(SyncControlCopy.menuTitle(failed), "Sync Now (last sync failed)")
        XCTAssertTrue(SyncControlCopy.buttonHelp(failed).contains("timeout"))
    }

    func testTheShortcutIsNotReply() {
        // ⌘R is Reply (MessageMenuCommands); the catalog must list ours.
        XCTAssertNotEqual(SyncControlCopy.shortcutDisplay, "⌘R")
        let catalogKeys = ShortcutCatalog.sections.flatMap(\.entries).map(\.keys)
        XCTAssertTrue(catalogKeys.contains(SyncControlCopy.shortcutDisplay))
    }
}

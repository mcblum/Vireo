import XCTest
@testable import Vireo

/// The list footer's status slot holds exactly ONE thing (0.0.79). Before this,
/// a background classification pass rendered *beside* the sync line, so an idle
/// mailbox showed "Last synced 2 minutes ago" next to a second spinner reading
/// "Screening senders…" — two status items competing in one caption-sized row.
final class FooterStatusLeadTests: XCTestCase {

    func test_backgroundPass_replacesTheSyncLine_ratherThanSittingBesideIt() {
        XCTAssertEqual(SyncFooter.statusLead(restoring: false, loadingAll: false, syncing: false, backgroundWork: true),
                       .backgroundWork,
                       "the pass takes the slot — the sync line does not also render")
    }

    func test_activeSync_outranksABackgroundPass() {
        XCTAssertEqual(SyncFooter.statusLead(restoring: false, loadingAll: false, syncing: true, backgroundWork: true),
                       .sync,
                       "a sync is the live job; the pass reads fine as 'later'")
    }

    func test_restore_winsOverEverything() {
        XCTAssertEqual(SyncFooter.statusLead(restoring: true, loadingAll: true, syncing: true, backgroundWork: true), .restore)
        XCTAssertEqual(SyncFooter.statusLead(restoring: true, loadingAll: false, syncing: false, backgroundWork: false), .restore)
    }

    func test_loadAll_takesTheSlot_soItNeverSpinsBesideAnother() {
        // "Load all" used to spin on the RIGHT of the same row, so an idle
        // mailbox mid-load showed the synced line AND a second spinner.
        XCTAssertEqual(SyncFooter.statusLead(restoring: false, loadingAll: true,
                                             syncing: false, backgroundWork: false), .loadingAll)
        XCTAssertEqual(SyncFooter.statusLead(restoring: false, loadingAll: true,
                                             syncing: false, backgroundWork: true), .loadingAll,
                       "the click the user just made outranks a background pass")
    }

    func test_idleWithNothingRunning_showsTheSyncLine() {
        XCTAssertEqual(SyncFooter.statusLead(restoring: false, loadingAll: false, syncing: false, backgroundWork: false), .sync)
    }

    func test_syncingWithNoPass_showsTheSyncLine() {
        XCTAssertEqual(SyncFooter.statusLead(restoring: false, loadingAll: false, syncing: true, backgroundWork: false), .sync)
    }
}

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

    /// 2026-12-22: sync was dead for 26 hours while the footer looked healthy.
    /// "No mail is arriving" is the one thing a routine pass must never cover.
    func test_stuckSync_outranksABackgroundPass() {
        XCTAssertEqual(SyncFooter.statusLead(restoring: false, loadingAll: false, syncing: false,
                                             backgroundWork: true, stalled: true), .sync,
                       "the stuck warning lives on the sync line — it must keep the slot")
        XCTAssertEqual(SyncFooter.statusLead(restoring: false, loadingAll: false, syncing: false,
                                             backgroundWork: true, stalled: false), .backgroundWork,
                       "…and a healthy idle mailbox still yields it to the pass")
    }

    func test_stuckMessage_saysWhatToDo() {
        XCTAssertTrue(SyncFooter.stalledMessage.contains("stuck"))
        XCTAssertTrue(SyncFooter.stalledMessage.contains("Quit and reopen"),
                      "a stuck pass can't be retried in place — the line must name the thing that works")
    }

    // MARK: - "Last synced" wording

    func test_syncedLabel_isJustNowOnlyForTheFirstSeconds() {
        let synced = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(SyncFooter.syncedLabel(synced, now: synced.addingTimeInterval(11)), "Synchronized just now")
        XCTAssertNotEqual(SyncFooter.syncedLabel(synced, now: synced.addingTimeInterval(12)), "Synchronized just now")
    }

    func test_syncedLabel_tracksTheClockItIsGiven() {
        // The label is a pure function of (sync time, now): hours later it
        // must not read what it read at sixteen minutes.
        let synced = Date(timeIntervalSince1970: 1_000_000)
        let atSixteenMinutes = SyncFooter.syncedLabel(synced, now: synced.addingTimeInterval(16 * 60))
        let hoursLater = SyncFooter.syncedLabel(synced, now: synced.addingTimeInterval(9 * 3600))
        XCTAssertTrue(atSixteenMinutes.hasPrefix("Last synced "))
        XCTAssertTrue(atSixteenMinutes.contains("16"))
        XCTAssertNotEqual(atSixteenMinutes, hoursLater)
        XCTAssertTrue(hoursLater.contains("9"))
    }

    func test_idleWithNothingRunning_showsTheSyncLine() {
        XCTAssertEqual(SyncFooter.statusLead(restoring: false, loadingAll: false, syncing: false, backgroundWork: false), .sync)
    }

    func test_syncingWithNoPass_showsTheSyncLine() {
        XCTAssertEqual(SyncFooter.statusLead(restoring: false, loadingAll: false, syncing: true, backgroundWork: false), .sync)
    }
}

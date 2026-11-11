import XCTest
@testable import Vireo

/// The not-spam reconcile's two pure pieces (see TriageEngine.reconcileNotSpamRouting):
/// the stranded-rescue selector, and the junk-folder file filter that keeps a
/// reconcile from dragging a message's INBOX/All Mail duplicates into INBOX.
@MainActor
final class SpamReconcileTests: XCTestCase {

    // MARK: stranded-rescue selector

    func test_selector_isNilWithoutJunkFolders() {
        XCTAssertNil(TriageEngine.strandedRescueSelector(junkPaths: []))
    }

    func test_selector_matchesOnlyMarkedRescuesInJunkFolder() {
        let sel = TriageEngine.strandedRescueSelector(junkPaths: ["work/Spam"])
        XCTAssertEqual(sel, "(folder:\"work/Spam\") and tag:rescue-routing and not tag:spam")
    }

    func test_selector_orJoinsMultipleAccountsAndQuotesSpaces() {
        let sel = TriageEngine.strandedRescueSelector(junkPaths: ["work/Spam", "gmail/[Gmail]/Spam"])
        XCTAssertEqual(sel, "(folder:\"work/Spam\" or folder:\"gmail/[Gmail]/Spam\") and tag:rescue-routing and not tag:spam")
    }

    // MARK: stranded-spam / external-rescue selectors (the move-it-back war fix)

    func test_strandedSpamSelector_requiresTheRoutingMarker() {
        XCTAssertNil(TriageEngine.strandedSpamSelector(inboxClause: ""))
        XCTAssertEqual(TriageEngine.strandedSpamSelector(inboxClause: "folder:\"work/INBOX\""),
                       "tag:spam and tag:spam-routing and (folder:\"work/INBOX\")")
    }

    func test_externalRescueSelector_matchesSpamWithoutTheMarker() {
        XCTAssertNil(TriageEngine.externalRescueSelector(inboxClause: ""))
        XCTAssertEqual(TriageEngine.externalRescueSelector(inboxClause: "folder:\"work/INBOX\" or folder:\"gmail/INBOX\""),
                       "tag:spam and not tag:spam-routing and (folder:\"work/INBOX\" or folder:\"gmail/INBOX\")")
    }

    /// The two selectors partition spam-tagged inbox files: every such file is
    /// either a filing Vireo owes the server (re-route) or an external rescue
    /// (honor) — never both, so the reconcile can't fight itself.
    func test_selectors_areMutuallyExclusiveOnTheMarker() {
        let stranded = TriageEngine.strandedSpamSelector(inboxClause: "folder:\"a/INBOX\"")!
        let rescued = TriageEngine.externalRescueSelector(inboxClause: "folder:\"a/INBOX\"")!
        XCTAssertTrue(stranded.contains("tag:spam-routing"))
        XCTAssertTrue(rescued.contains("not tag:spam-routing"))
    }

    // MARK: junk-folder file filter

    override func tearDown() {
        MbsyncConfig.maildirRootOverride = nil
        super.tearDown()
    }

    func test_junkFolderFiles_keepsOnlyJunkCopies() {
        MbsyncConfig.maildirRootOverride = "/mail"
        let junk = ["work/Spam", "gmail/[Gmail]/Spam"]
        let files = [
            "/mail/work/Spam/cur/1:2,S",             // stranded rescue — keep
            "/mail/work/INBOX/cur/1:2,S",            // duplicate already home — drop
            "/mail/gmail/[Gmail]/Spam/new/2",        // nested junk path — keep
            "/mail/gmail/[Gmail]/All Mail/cur/2:2,", // duplicate elsewhere — drop
            "/elsewhere/work/Spam/cur/3:2,S",        // outside the maildir root — drop
        ]
        XCTAssertEqual(MaildirMessage.junkFolderFiles(files, junkPaths: junk),
                       ["/mail/work/Spam/cur/1:2,S", "/mail/gmail/[Gmail]/Spam/new/2"])
    }

    func test_junkFolderFiles_emptyJunkListDropsEverything() {
        MbsyncConfig.maildirRootOverride = "/mail"
        XCTAssertEqual(MaildirMessage.junkFolderFiles(["/mail/work/Spam/cur/1:2,S"], junkPaths: []), [])
    }

    // MARK: stranded-restore selector (undone deletes still stuck in Trash)

    func test_restoreSelector_isNilWithoutTrashFolders() {
        XCTAssertNil(TriageEngine.strandedRestoreSelector(trashPaths: []))
    }

    func test_restoreSelector_matchesRestorePendingInTrash() {
        let sel = TriageEngine.strandedRestoreSelector(trashPaths: ["work/Trash", "gmail/[Gmail]/Trash"])
        XCTAssertEqual(sel, "(folder:\"work/Trash\" or folder:\"gmail/[Gmail]/Trash\") and tag:restore-pending")
    }

    // MARK: stranded-trash selector (deletes the server never heard about)

    func test_trashSelector_liftsDeletedExclusionAndScopesToInbox() {
        XCTAssertNil(TriageEngine.strandedTrashSelector(inboxClause: ""))
        XCTAssertEqual(TriageEngine.strandedTrashSelector(inboxClause: "folder:\"work/INBOX\""),
                       "tag:deleted and (folder:\"work/INBOX\")")
    }

    // MARK: orphan mapping (server confirmed a message gone → purge its local file)

    func test_orphanPaths_mapsUnresolvedBackToTheirFiles() {
        let pending: [(path: String, folder: String, messageID: String)] = [
            ("/mail/work/INBOX/cur/a", "INBOX", "gone@x"),
            ("/mail/work/INBOX/cur/b", "INBOX", "still-there@x"),
            ("/mail/work/Archive/cur/c", "Archive", "gone@x"),   // same id, different folder — not reported
        ]
        let unresolved: [(folder: String, messageID: String)] = [("INBOX", "gone@x")]
        XCTAssertEqual(AppState.orphanPaths(pending: pending, unresolved: unresolved),
                       ["/mail/work/INBOX/cur/a"])
    }

    func test_orphanPaths_emptyUnresolvedPurgesNothing() {
        let pending: [(path: String, folder: String, messageID: String)] = [
            ("/mail/work/INBOX/cur/a", "INBOX", "m@x"),
        ]
        XCTAssertEqual(AppState.orphanPaths(pending: pending, unresolved: []), [])
    }
}

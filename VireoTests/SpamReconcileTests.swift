import XCTest
@testable import Vireo

/// The not-spam reconcile's two pure pieces (see AppState.reconcileNotSpamRouting):
/// the stranded-rescue selector, and the junk-folder file filter that keeps a
/// reconcile from dragging a message's INBOX/All Mail duplicates into INBOX.
@MainActor
final class SpamReconcileTests: XCTestCase {

    // MARK: stranded-rescue selector

    func test_selector_isNilWithoutJunkFolders() {
        XCTAssertNil(AppState.strandedRescueSelector(junkPaths: []))
    }

    func test_selector_matchesCheckedButNotSpamInJunkFolder() {
        let sel = AppState.strandedRescueSelector(junkPaths: ["work/Spam"])
        XCTAssertEqual(sel, "(folder:\"work/Spam\") and tag:spam-checked and not tag:spam")
    }

    func test_selector_orJoinsMultipleAccountsAndQuotesSpaces() {
        let sel = AppState.strandedRescueSelector(junkPaths: ["work/Spam", "gmail/[Gmail]/Spam"])
        XCTAssertEqual(sel, "(folder:\"work/Spam\" or folder:\"gmail/[Gmail]/Spam\") and tag:spam-checked and not tag:spam")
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
        XCTAssertEqual(AppState.junkFolderFiles(files, junkPaths: junk),
                       ["/mail/work/Spam/cur/1:2,S", "/mail/gmail/[Gmail]/Spam/new/2"])
    }

    func test_junkFolderFiles_emptyJunkListDropsEverything() {
        MbsyncConfig.maildirRootOverride = "/mail"
        XCTAssertEqual(AppState.junkFolderFiles(["/mail/work/Spam/cur/1:2,S"], junkPaths: []), [])
    }

    // MARK: stranded-restore selector (undone deletes still stuck in Trash)

    func test_restoreSelector_isNilWithoutTrashFolders() {
        XCTAssertNil(AppState.strandedRestoreSelector(trashPaths: []))
    }

    func test_restoreSelector_matchesRestorePendingInTrash() {
        let sel = AppState.strandedRestoreSelector(trashPaths: ["work/Trash", "gmail/[Gmail]/Trash"])
        XCTAssertEqual(sel, "(folder:\"work/Trash\" or folder:\"gmail/[Gmail]/Trash\") and tag:restore-pending")
    }

    // MARK: stranded-trash selector (deletes the server never heard about)

    func test_trashSelector_liftsDeletedExclusionAndScopesToInbox() {
        XCTAssertNil(AppState.strandedTrashSelector(inboxClause: ""))
        XCTAssertEqual(AppState.strandedTrashSelector(inboxClause: "folder:\"work/INBOX\""),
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

import XCTest
@testable import Vireo

/// BACKUPS.md Phase A, Stage 2 — the pure selector `emptyFolder`/`deleteFolder`
/// use to resolve tombstone-worthy ids BEFORE the server call. IMAP-backed
/// behavior (the actual empty/delete + `publishPurge` wiring) needs a live
/// mailbox and is exercised by the Docker integration fixture, not the unit
/// suite — this pins the query-building contract in isolation.
final class FolderStoreFallenTests: XCTestCase {

    func test_unexcludedFolderSelector_namesBothExcludeTags() {
        let folder = MailFolder(accountMaildir: "acct", relativePath: "Trash",
                                display: "Trash", icon: "trash", common: .trash)
        let q = FolderStore.unexcludedFolderSelector(folder)
        XCTAssertTrue(q.contains("path:acct/Trash/**"))
        XCTAssertTrue(q.contains("tag:deleted or not tag:deleted"))
        XCTAssertTrue(q.contains("tag:spam or not tag:spam"))
    }

    func test_unexcludedFolderSelector_worksForAnyFolderNotJustTrash() {
        let folder = MailFolder(accountMaildir: "acct", relativePath: "Newsletters",
                                display: "Newsletters", icon: "tray", common: nil)
        let q = FolderStore.unexcludedFolderSelector(folder)
        XCTAssertTrue(q.contains("path:acct/Newsletters/**"))
    }

    /// 0.0.74 — Empty and Delete do genuinely different things to subfolders,
    /// so they must not share a selector. `emptyMailbox` expunges exactly ONE
    /// mailbox; a recursive selector there would tombstone every message in
    /// every subfolder as permanently deleted while it is still alive on the
    /// server and still in the subfolder. Delete stays recursive because IMAP
    /// DELETE and the local `removeItem` really do take the subtree.
    func test_nonRecursiveSelector_scopesToTheOneFolder() {
        let folder = MailFolder(accountMaildir: "acct", relativePath: "Work",
                                display: "Work", icon: "folder", common: nil)
        let empty = FolderStore.unexcludedFolderSelector(folder, recursive: false)
        XCTAssertTrue(empty.contains("folder:\"acct/Work\""))
        XCTAssertFalse(empty.contains("path:acct/Work/**"),
                       "Empty Folder must not tombstone subfolders it never expunges")
        // The exclude-tag lift survives either way — that is what lets Empty
        // name mail in a Spam/Trash folder at all.
        XCTAssertTrue(empty.contains("tag:deleted or not tag:deleted"))
        XCTAssertTrue(empty.contains("tag:spam or not tag:spam"))

        let delete = FolderStore.unexcludedFolderSelector(folder, recursive: true)
        XCTAssertTrue(delete.contains("path:acct/Work/**"))
    }

    // MARK: - Delete policy (0.0.74)

    private func f(_ path: String, _ role: CommonFolder?) -> MailFolder {
        MailFolder(accountMaildir: "acct", relativePath: path, display: path,
                   icon: "folder", common: role)
    }

    /// The old guard was `common == nil` — "never delete a system folder" —
    /// which also refused REDUNDANT ones. A real account carries `Deleted
    /// Messages` beside `Trash` and `Sent Messages` beside `Sent`; ten such
    /// folders were empty and undeletable (field cleanup 2026-09-11).
    func test_redundantEmptyRoleFolderIsDeletable() {
        let all = [f("Trash", .trash), f("Deleted Messages", .trash)]
        XCTAssertNil(FolderStore.deletionRefusal(all[1], in: all, messageCount: 0))
    }

    /// …but the one the account actually relies on is still protected.
    func test_theOnlyFolderForARoleIsNeverDeletable() {
        let all = [f("Trash", .trash), f("Receipts", nil)]
        let refusal = FolderStore.deletionRefusal(all[0], in: all, messageCount: 0)
        XCTAssertNotNil(refusal)
        XCTAssertTrue(refusal!.contains("only"))
    }

    /// A redundant role folder with mail in it must be emptied first — deleting
    /// it would destroy the mail, which is exactly what the guard is for.
    func test_redundantRoleFolderWithMailIsRefused() {
        let all = [f("Sent", .sent), f("Sent Messages", .sent)]
        let refusal = FolderStore.deletionRefusal(all[1], in: all, messageCount: 268)
        XCTAssertNotNil(refusal)
        XCTAssertTrue(refusal!.contains("268"))
    }

    /// A label carries no role, so it was always deletable and still is —
    /// including when it holds mail (the confirm covers that).
    func test_labelsAreAlwaysDeletable() {
        let all = [f("Trash", .trash), f("Receipts", nil)]
        XCTAssertNil(FolderStore.deletionRefusal(all[1], in: all, messageCount: 99))
    }
}
